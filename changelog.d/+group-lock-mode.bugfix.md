A group lock is accepted only when its mode is exactly 0660, including
the set-id and sticky bits.
A file with any other mode is refused before an owner rewrite to 0660.
