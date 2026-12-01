;; SPDX-License-Identifier: 0BSD
(module
  (import "ashell_v1" "process_exec_at"
    (func $exec (param i32 i32 i32 i32 i32 i32 i32) (result i32)))
  (import "wasi_snapshot_preview1" "fd_write"
    (func $write (param i32 i32 i32 i32) (result i32)))
  (import "wasi_snapshot_preview1" "proc_exit" (func $exit (param i32)))
  (memory (export "memory") 1)
  (data (i32.const 32) "absent")
  (data (i32.const 48) "replacement")
  (data (i32.const 64) "E")
  (data (i32.const 80) "literal argv[0]")
  (func $invoke (param $path i32) (param $length i32) (result i32)
    ;; Use the private cwd selector and a literal argv[0], not a command string.
    (call $exec (i32.const 2147483647) (local.get $path) (local.get $length)
      (i32.const 0) (i32.const 2) (i32.const 0) (i32.const 0)))
  (func (export "_start") (local $error i32)
    (i32.store (i32.const 0) (i32.const 80))
    (i32.store (i32.const 4) (i32.const 15))
    (i32.store (i32.const 8) (i32.const 80)) ;; A non-null empty argument.
    (i32.store (i32.const 16) (i32.const 64))
    (i32.store (i32.const 20) (i32.const 1))
    (local.set $error (call $invoke (i32.const 32) (i32.const 6)))
    (if (i32.ne (local.get $error) (i32.const -44)) ;; ENOENT
      (then (call $exit (i32.sub (i32.const 0) (local.get $error))) (unreachable)))
    (if (call $write (i32.const 1) (i32.const 16) (i32.const 1) (i32.const 24))
      (then (call $exit (i32.const 90))))
    (drop (call $invoke (i32.const 48) (i32.const 11)))
    (call $exit (i32.const 91))))
