;; SPDX-License-Identifier: 0BSD
(module
  (import "wasi_snapshot_preview1" "args_sizes_get"
    (func $sizes (param i32 i32) (result i32)))
  (import "wasi_snapshot_preview1" "args_get"
    (func $args (param i32 i32) (result i32)))
  (import "wasi_snapshot_preview1" "environ_sizes_get"
    (func $env (param i32 i32) (result i32)))
  (import "wasi_snapshot_preview1" "fd_write"
    (func $write (param i32 i32 i32 i32) (result i32)))
  (import "wasi_snapshot_preview1" "proc_exit" (func $exit (param i32)))
  (memory (export "memory") 1)
  (data (i32.const 64) "literal argv[0]\00\00")
  (data (i32.const 96) "R\n")
  (func (export "_start") (local $i i32)
    (if (call $sizes (i32.const 0) (i32.const 4)) (then (call $exit (i32.const 92))))
    (if (i32.ne (i32.load (i32.const 0)) (i32.const 2)) (then (call $exit (i32.const 93))))
    (if (i32.ne (i32.load (i32.const 4)) (i32.const 17)) (then (call $exit (i32.const 94))))
    (if (call $args (i32.const 0) (i32.const 32)) (then (call $exit (i32.const 95))))
    (loop $compare
      (if (i32.ne
        (i32.load8_u (i32.add (i32.const 32) (local.get $i)))
        (i32.load8_u (i32.add (i32.const 64) (local.get $i))))
        (then (call $exit (i32.const 96))))
      (local.set $i (i32.add (local.get $i) (i32.const 1)))
      (br_if $compare (i32.lt_u (local.get $i) (i32.const 17))))
    (if (call $env (i32.const 0) (i32.const 4)) (then (call $exit (i32.const 97))))
    (if (i32.or (i32.load (i32.const 0)) (i32.load (i32.const 4)))
      (then (call $exit (i32.const 98))))
    (i32.store (i32.const 8) (i32.const 96))
    (i32.store (i32.const 12) (i32.const 2))
    (if (call $write (i32.const 1) (i32.const 8) (i32.const 1) (i32.const 16))
      (then (call $exit (i32.const 99))))
    (call $exit (i32.const 37))))
