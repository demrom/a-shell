;; SPDX-License-Identifier: 0BSD
(module
  (import "wasi_snapshot_preview1" "path_open"
    (func $open (param i32 i32 i32 i32 i32 i64 i64 i32 i32) (result i32)))
  (import "wasi_snapshot_preview1" "fd_write"
    (func $write (param i32 i32 i32 i32) (result i32)))
  (import "wasi_snapshot_preview1" "fd_close" (func $close (param i32) (result i32)))
  (import "wasi_snapshot_preview1" "proc_exit" (func $exit (param i32)))
  (memory (export "memory") 1)
  (data (i32.const 32) "root-created.txt")
  (data (i32.const 64) "process-root-create-ok\n")
  (func $create (result i32)
    ;; First a-Shell root preopen (WebView cwd, WasmKit legacy root).
    ;; O_CREAT | O_EXCL; FD_WRITE.
    (call $open (i32.const 3) (i32.const 0) (i32.const 32) (i32.const 16)
      (i32.const 5) (i64.const 64) (i64.const 0) (i32.const 0) (i32.const 0)))
  (func (export "_start") (local $fd i32)
    (local $error i32)
    (local.set $error (call $create))
    (if (local.get $error) (then (call $exit (local.get $error))))
    (local.set $fd (i32.load (i32.const 0)))
    (i32.store (i32.const 8) (i32.const 64))
    (i32.store (i32.const 12) (i32.const 23))
    (if (call $write (local.get $fd) (i32.const 8) (i32.const 1) (i32.const 16))
      (then (call $exit (i32.const 91))))
    (if (i32.ne (i32.load (i32.const 16)) (i32.const 23))
      (then (call $exit (i32.const 92))))
    (if (call $close (local.get $fd)) (then (call $exit (i32.const 93))))
    (if (i32.ne (call $create) (i32.const 20)) ;; EEXIST
      (then (call $exit (i32.const 94))))))
