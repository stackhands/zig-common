import ComparatorChallenges.FrontDoorModel

/-
  Trusted statements for FrontDoor.
  The solution module FrontDoor proves these statements.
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
