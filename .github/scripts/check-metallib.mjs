import { readFileSync } from "node:fs";

const buf = readFileSync(process.argv[2]);
if (buf.subarray(0, 4).toString("ascii") !== "MTLB") throw new Error("Invalid metallib magic");
const major = buf.readUInt16LE(12);
const minor = buf.readUInt16LE(14);
if (major > 14 || (major === 14 && minor > 0)) {
  throw new Error("The shader library requires a newer macOS version than 14.0.");
}
console.log("Verified Metal deployment target", major + "." + minor);
