;; SPDX-License-Identifier: 0BSD
;; Transform with Binaryen Asyncify and the package fork profile. The expected
;; child exit is 110. Replaying _start without a rewind cannot reach that exit.
(module
  (import "ashell_v1" "process_fork" (func $fork (param i32 i32) (result i32)))
  (import "wasi_snapshot_preview1" "proc_exit" (func $exit (param i32)))
  (import "wasi_snapshot_preview1" "fd_write" (func $write (param i32 i32 i32 i32) (result i32)))
  (memory (export "memory") 2 3)
  (global (export "__stack_pointer") (mut i32) (i32.const 131072))
  (global $counter (mut i32) (i32.const 0))
  (func $initialize
    global.get $counter i32.eqz
    if (result i32) i32.const 11 else i32.const 70 end
    global.set $counter)
  (start $initialize)
  (func (export "_start") (local $saved i32)
    i32.const 1 memory.grow drop
    i32.const 0 i32.const 22 i32.store8
    i32.const 131072 i32.const 44 i32.store8
    global.get $counter i32.const 22 i32.add local.set $saved
    i32.const 64 i32.const 65544 call $fork
    i32.eqz
    if
      i32.const 8 i32.const 16 i32.store
      i32.const 12 i32.const 1 i32.store
      i32.const 16 i32.const 80 i32.store8
      i32.const 60 i32.const 8 i32.const 1 i32.const 24 call $write
      if i32.const 92 call $exit unreachable end
      global.get $counter local.get $saved i32.add
      i32.const 0 i32.load8_u i32.add
      i32.const 131072 i32.load8_u i32.add
      call $exit
      unreachable
    end
    i32.const 91 call $exit
    unreachable))
