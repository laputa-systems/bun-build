import { dlopen, FFIType } from "bun:ffi";
const lib = dlopen(process.env.QUALIFY_FFI_LIBRARY!, { add: { args: [FFIType.i32, FFIType.i32], returns: FFIType.i32 } });
console.log(`ffi ${lib.symbols.add(40, 2)}`);
lib.close();
