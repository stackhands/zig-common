/-
  Expected failure of OneBuffer.
  Covers scanModulesDirs, walkModuleDirArmed and loadInventoryDir
  in src/inventory.zig.
  A fresh buffer on the next listing allocates a second buffer.
-/

inductive Nm where
  | a
  | b
  | none
  deriving DecidableEq, Repr

structure Handle where
  owned : Bool
  name : Nm
  slot : Nat
  deriving DecidableEq, Repr

def capture (copy : Bool) (buf : List Nm) (slot : Nat) : Handle :=
  { owned := copy, name := buf.getD slot .none, slot := slot }

structure Walk where
  buf : List Nm
  buffers : Nat
  recorded : List Handle
  listed : List Nm
  deriving DecidableEq, Repr

def listInto (reuse : Bool) (w : Walk) (batch : List Nm) : Walk :=
  { w with buf := batch, buffers := if reuse then w.buffers else w.buffers + 1 }

def record (copy : Bool) (w : Walk) (slot : Nat) : Walk :=
  { w with
    recorded := w.recorded ++ [capture copy w.buf slot],
    listed := w.listed ++ [w.buf.getD slot .none] }

def start : Walk :=
  { buf := [.a, .none], buffers := 1, recorded := [], listed := [] }

#eval (listInto false (record false start 0) [.none, .b]).buffers

/-- False. The second listing allocates another buffer. -/
theorem fresh_is_one_buffer :
    (listInto false (record false start 0) [.none, .b]).buffers = 1 := by
  decide
