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

pub type AppError {
  WatchExecTrouble(watchexec.WatchexecError)
  CantDetectProjectName
}

pub type Options {
  Options(
    project_root: String,
    debounce: Int,
    port: Int,
    project_name: String,
    log_level: wisp.LogLevel,
  )
}

pub opaque type Context {
  Context(
    project_root: String,
    instance: WatchexecInstance,
    timer: option.Option(process.Timer),
    // how long to wait before rebuilding the docs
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

pub fn main() {
  let options =
    Options(
      project_root: ".",
      debounce: 2000,
      port: 8002,
      project_name: "",
      log_level: wisp.DebugLevel,
    )
  use project_name <- result.try(get_project_name_from_path(
    options.project_root,
  ))
  let _ = start(Options(..options, project_name:))
  Ok(process.sleep_forever())
}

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
        Error(_) -> Error(CantDetectProjectName)
      }
    }
    Error(_) -> Error(CantDetectProjectName)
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
