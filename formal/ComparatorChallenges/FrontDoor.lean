import ComparatorChallenges.FrontDoorModel

/-
  Trusted statements for FrontDoor.
  The solution module FrontDoor proves these statements.
-/

namespace FrontDoor

theorem only_known_tools_dispatch : onlyKnownDispatch = true := by
  sorry

theorem args_pass_through : argsPassThrough = true := by
  sorry

theorem status_passes_through : statusPassThrough = true := by
  sorry

theorem unlisted_call_refused : unlistedRefused = true := by
  sorry

theorem arguments_refused : argumentsRefused = true := by
  sorry

theorem closed_session_refused : closedRefused = true := by
  sorry

theorem listed_call_runs : listedRuns = true := by
  sorry

theorem frame_bounded : frameBounded = true := by
  sorry

theorem output_bounded : outputBounded = true := by
  sorry

theorem time_bounded : timeBounded = true := by
  sorry

end FrontDoor
