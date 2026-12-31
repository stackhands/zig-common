import ComparatorChallenges.MountInfoModel

/-
  Data invariants for unescapeInto, entries, holdingMount and devicePath in src/mountinfo.zig.
  Bytes are numbers, and a path is a list of components after its leading slash.
  A line of the mount table is given already split into fields.
  The model leaves out relative paths, the 4096-byte limit and roots that are not paths.
  Each theorem checks fixed sample values.
-/

namespace MountInfo

theorem octal_escape_decodes :
    unescape [97, 92, 48, 52, 48] = [97, 32] ∧ unescape [92, 92, 48, 52, 48] = [92, 32] := by
  decide

theorem high_byte_survives :
    unescape [92, 51, 55, 55, 255] = [255, 255] := by
  decide

theorem bad_escape_stays :
    unescape [92, 52, 48, 48] = [92, 52, 48, 48] ∧ unescape [92, 48, 56, 48] = [92, 48, 56, 48] ∧
    unescape [92, 48, 52] = [92, 48, 52] := by
  decide

theorem device_kept :
    (entries [⟨5, [7], [.comp 1], true⟩, ⟨6, [], [], true⟩]).map Entry.device = [5, 6] := by
  decide

theorem unseparated_line_skipped :
    (entries [⟨5, [], [], false⟩, ⟨6, [], [], true⟩]).map Entry.device = [6] := by
  decide

theorem deepest_mount_wins :
    (holding sample [1, 2, 3]).map Entry.device = some 3 ∧ (holding sample.reverse [1, 2, 3]).map Entry.device = some 3 := by
  decide

theorem later_equal_mount_wins :
    (holding stacked [1]).map Entry.device = some 3 ∧ (holding stacked []).map Entry.device = some 4 := by
  decide

theorem device_path_joins_root :
    devicePath sample [.comp 1, .comp 4] = some (2, [7, 4]) ∧ devicePath sample [.comp 1] = some (2, [7]) ∧
    devicePath sample [.comp 5] = some (1, [5]) := by
  decide

theorem device_path_resolves_up :
    devicePath sample [.comp 1, .up, .comp 5] = some (1, [5]) ∧
    devicePath sample [.comp 5, .up, .dot, .comp 1, .comp 4] = some (2, [7, 4]) := by
  decide

theorem uncovered_path_is_none :
    devicePath (sample.drop 1) [.comp 5] = none ∧ devicePath [] [.comp 1] = none := by
  decide

end MountInfo
