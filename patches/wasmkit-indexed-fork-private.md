# WasmKit ASW2 patch receipt

Use `demrom/WasmKit` branch `work/sw1qf-13-55-process-runtime` at `01a9162cd3eeaccf079a977e5345d7004f9c97b5` as the forward source pin once the lead publishes it. Its parent is `c8b8f25453010a0af5b53e1cc60b3db37596a61f`, tree-identical to the signed WasmKit sync engine `101c6678e513d6eed0a41454e251f1e8c2946ed1`.

The adjacent `.patch` preserves the original build input. The signed ASW2 evidence used `aad608b8a93533952678907712fa752c922b54eb` on `a40a3297b473eb65c944877503cb62288845bac0`. `git range-diff aad608b8^..aad608b8 01a9162^..01a9162` matches the transplanted change. This does not establish that the forward source pin ran on either device.
