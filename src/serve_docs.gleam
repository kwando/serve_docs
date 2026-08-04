//// _serve_docs_ is a dev tool that watches `.gleam` and `README.md` files in a
//// Gleam project, runs `gleam docs build` on changes, and serves the output
//// via HTTP (mist/wisp stack).
////
//// Run it inside any Gleam project directory:
////
////     gleam run
////     gleam run -- --port 8080 --debounce 2000 --log-level info
////     gleam run -- --project-root /path/to/other-project
////
//// ## Architecture
////
//// A static supervisor spawns two children:
////
//// - A file-watcher actor (watchexec) that debounces file change events
////   and spawns a delayed `gleam docs build` subprocess.
//// - An HTTP server (mist via wisp_mist) that serves the generated docs
////   from `build/dev/docs/<project_name>/`.

import argv
import clip
import clip/help
import clip/opt
import filepath
import gleam/bool
import gleam/erlang/process.{type Subject}
import gleam/io
import gleam/option.{None, Some}
import gleam/otp/actor
import gleam/otp/static_supervisor
import gleam/otp/supervision
import gleam/result
import gleam/string
import mist
import shellout
import simplifile
import tom
import watchexec.{type WatchexecInstance}
import wisp
import wisp/wisp_mist

const default_debounce = 3000

/// Errors that can occur during startup or operation.
pub type AppError {
  /// Failed to initialise the file-system watcher.
  WatchExecTrouble(watchexec.WatchexecError)
  /// Could not read the `name` field from `gleam.toml`.
  CantDetectProjectName
  /// Invalid CLI arguments.
  CliError(String)
  /// Failed to read `gleam.toml` from the project root.
  CantReadGleamToml(simplifile.FileError, path: String)
  /// `gleam.toml` exists but is not valid TOML.
  CantParseGleamToml
}

/// Runtime configuration built from CLI arguments.
pub type Options {

  Options(
    /// Root directory of the Gleam project to watch and serve.
    project_root: String,
    /// Debounce period in milliseconds before triggering a rebuild.
    debounce: Int,
    /// HTTP port for the docs server.
    port: Int,
    /// Project name (read from `gleam.toml`). Used to locate the docs output
    /// directory at `build/dev/docs/<project_name>/`.
    project_name: String,
    /// Wisp log-level filter.
    log_level: wisp.LogLevel,
  )
}

/// Internal actor state for the file-watcher process.
pub opaque type Context {
  Context(
    project_root: String,
    instance: WatchexecInstance,
    timer: option.Option(process.Timer),
    debounce_timeout: Int,
    self: Subject(Message),
    rebuild_in_progress: Bool,
    pending_rebuilds: Int,
    next_rebuild_id: Int,
  )
}

type Message {
  WatchexecEvents(watchexec.WatchexecData)
  RunAction
  RebuildDone(Int)
}

/// Entrypoint: parse CLI args, detect the project name from `gleam.toml`,
/// start the supervisor, then sleep forever.
pub fn main() {
  case
    {
      use options <- result.try(
        start_command()
        |> clip.run(argv.load().arguments)
        |> result.map_error(CliError),
      )

      use project_name <- result.try(get_project_name_from_path(
        options.project_root,
      ))
      let _ = start(Options(..options, project_name:))
      Ok(process.sleep_forever())
    }
  {
    Ok(_) -> Nil
    Error(error) ->
      error_to_string(error)
      |> io.println_error
  }
}

fn error_to_string(error: AppError) -> String {
  case error {
    WatchExecTrouble(_) -> "cant start watchexec"
    CantDetectProjectName -> "cannot detect project name"
    CliError(message) -> message
    CantReadGleamToml(error, path) ->
      "failed to read " <> path <> "\n" <> simplifile.describe_error(error)
    CantParseGleamToml -> "cannot parse gleam toml in project"
  }
}

/// Start the file-watcher and HTTP server under a static supervisor.
/// The docs server serves files from `build/dev/docs/<project_name>/`.
pub fn start(
  options: Options,
) -> Result(actor.Started(static_supervisor.Supervisor), actor.StartError) {
  wisp.configure_logger()

  let docs_path =
    filepath.join(options.project_root, "build/dev/docs")
    |> filepath.join(options.project_name)
  io.println("serving docs from " <> docs_path)
  wisp.set_logger_level(options.log_level)

  static_supervisor.new(static_supervisor.OneForOne)
  |> static_supervisor.add(file_watcher_supervised(options))
  |> static_supervisor.add(mist_supervised(options, docs_path))
  |> static_supervisor.start
}

fn file_watcher_supervised(options: Options) {
  use <- supervision.worker

  actor.new_with_initialiser(1000, fn(self) {
    let assert Ok(instance) =
      watchexec.new(options.project_root)
      |> watchexec.filter("*.gleam")
      |> watchexec.filter("README.md")
      |> watchexec.start()
      |> result.map_error(WatchExecTrouble)

    let selector =
      process.new_selector()
      |> watchexec.select(instance, WatchexecEvents)
      |> process.select(self)

    actor.initialised(
      Context(
        project_root: options.project_root,
        instance:,
        timer: None,
        debounce_timeout: 1000,
        self:,
        rebuild_in_progress: False,
        pending_rebuilds: 0,
        next_rebuild_id: 1,
      )
      |> schedule_action,
    )
    |> actor.selecting(selector)
    |> Ok
  })
  |> actor.on_message(fn(ctx, msg) {
    case msg {
      WatchexecEvents(data) -> {
        case watchexec.parse_data(ctx.instance, data) {
          Ok(#(instance, events)) -> {
            Context(..ctx, instance:)
            |> handle_watchexec_events(events)
            |> schedule_action
            |> actor.continue
          }
          Error(_) -> actor.continue(ctx)
        }
      }
      RunAction -> {
        use <- bool.guard(
          when: ctx.rebuild_in_progress,
          return: actor.continue(
            Context(..ctx, pending_rebuilds: ctx.pending_rebuilds + 1),
          ),
        )

        actor.continue(Context(..rebuild_docs(ctx), timer: None))
      }
      RebuildDone(ref) -> {
        case ctx.pending_rebuilds > 0 {
          True -> {
            wisp.log_debug(
              "rebuilding docs again since we got updates while building "
              <> string.inspect(ref),
            )

            actor.continue(
              Context(
                ..rebuild_docs(ctx),
                timer: None,
                pending_rebuilds: 0,
                rebuild_in_progress: True,
              ),
            )
          }
          False ->
            actor.continue(
              Context(..ctx, timer: None, rebuild_in_progress: False),
            )
        }
      }
    }
  })
  |> actor.start
}

fn mist_supervised(options: Options, docs_path: String) {
  let secret_key_base = wisp.random_string(64)
  use <- supervision.worker

  wisp_mist.handler(
    fn(req) {
      use <- wisp.log_request(req)
      use <- wisp.serve_static(req, under: "/", from: docs_path)
      case wisp.path_segments(req) {
        [] -> wisp.redirect("/index.html")
        _ -> wisp.not_found()
      }
    },
    secret_key_base,
  )
  |> mist.new
  |> mist.port(options.port)
  |> mist.start
}

fn schedule_action(ctx: Context) -> Context {
  let _cancelation = ctx.timer |> option.map(process.cancel_timer)

  Context(
    ..ctx,
    debounce_timeout: 1000,
    timer: Some(process.send_after(ctx.self, ctx.debounce_timeout, RunAction)),
  )
}

fn handle_watchexec_events(ctx: Context, events: List(watchexec.FileEvent)) {
  case events {
    [] -> ctx
    [event, ..events] -> {
      wisp.log_debug(string.inspect(event))
      handle_watchexec_events(ctx, events)
    }
  }
}

fn get_project_name_from_path(path: String) -> Result(String, AppError) {
  let gleam_toml_path = filepath.join(path, "gleam.toml")
  case simplifile.read(gleam_toml_path) {
    Ok(data) -> {
      case tom.parse(data) {
        Ok(toml) -> {
          tom.get_string(toml, ["name"])
          |> result.replace_error(CantDetectProjectName)
        }
        Error(_) -> Error(CantParseGleamToml)
      }
    }
    Error(err) -> Error(CantReadGleamToml(err, gleam_toml_path))
  }
}

fn rebuild_docs(ctx: Context) {
  process.spawn(fn() {
    wisp.log_info("rebuilding docs " <> string.inspect(ctx.next_rebuild_id))
    process.sleep(5000)
    case shellout.command("gleam", ["docs", "build"], ".", []) {
      Ok(_output) -> {
        wisp.log_info("docs rebuilt " <> string.inspect(ctx.next_rebuild_id))
      }
      Error(#(_exit_code, message)) -> {
        wisp.log_error("failed to build docs \n" <> message)
      }
    }
    process.send(ctx.self, RebuildDone(ctx.next_rebuild_id))
  })

  Context(
    ..ctx,
    next_rebuild_id: ctx.next_rebuild_id + 1,
    rebuild_in_progress: True,
  )
}

fn start_command() -> clip.Command(Options) {
  let port_opt =
    opt.new("port")
    |> opt.int
    |> opt.default(8002)
    |> opt.help("port to run the docs server on")

  let project_root_opt =
    opt.new("project-root")
    |> opt.default(".")
    |> opt.help("the root of the project")

  let debounce_opt =
    opt.new("debounce")
    |> opt.int
    |> opt.default(default_debounce)
    |> opt.help("how long after changes have been made (milliseconds)")

  let log_level_opt =
    opt.new("log-level")
    |> opt.try_map(fn(value) {
      case string.lowercase(value) {
        "emergency" -> Ok(wisp.EmergencyLevel)
        "alert" -> Ok(wisp.AlertLevel)
        "critical" -> Ok(wisp.CriticalLevel)
        "error" -> Ok(wisp.ErrorLevel)
        "warning" -> Ok(wisp.WarningLevel)
        "notice" -> Ok(wisp.NoticeLevel)
        "info" -> Ok(wisp.InfoLevel)
        "debug" -> Ok(wisp.DebugLevel)
        _ -> Error("invalid log level")
      }
    })
    |> opt.default(wisp.InfoLevel)
    |> opt.help("which log level to use")

  clip.command({
    use port <- clip.parameter
    use project_root <- clip.parameter
    use debounce <- clip.parameter
    use log_level <- clip.parameter

    Options(project_root:, debounce:, port:, project_name: "", log_level:)
  })
  |> clip.opt(port_opt)
  |> clip.opt(project_root_opt)
  |> clip.opt(debounce_opt)
  |> clip.opt(log_level_opt)
  |> clip.help(help.simple(
    "start",
    "Rebuild and serve your gleam documentation",
  ))
}
