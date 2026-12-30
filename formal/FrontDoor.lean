import ComparatorChallenges.FrontDoorModel

/-
  Data invariants for parseCommand, exec, Framer.next, Session.handle and Runner.run in src/frontdoor.zig.
  In the model, dispatch runs a known tool with the arguments it was given and ends as that tool ends.
  A tools/call runs a command only in an open session, for an allowlisted name and with no arguments.
  The model bounds message length, output and running time at 2.
  Each theorem checks one predicate over the fixed sample values.
-/

namespace FrontDoor

theorem only_known_tools_dispatch : onlyKnownDispatch = true := by
  decide

theorem args_pass_through : argsPassThrough = true := by
  decide

theorem status_passes_through : statusPassThrough = true := by
  decide

theorem unlisted_call_refused : unlistedRefused = true := by
  decide

theorem arguments_refused : argumentsRefused = true := by
  decide

theorem closed_session_refused : closedRefused = true := by
  decide

theorem listed_call_runs : listedRuns = true := by
  decide

theorem frame_bounded : frameBounded = true := by
  decide

theorem output_bounded : outputBounded = true := by
  decide

theorem time_bounded : timeBounded = true := by
  decide

end FrontDoor
