// An HTTP/2 server that refuses the first stream (RST_STREAM REFUSED_STREAM) and
// then STALLS the retry (never responds), so a test can verify the original
// request deadline cancels the stalled retry. Runs under Node because Bun's
// HTTP/2 server cannot yet send RST_STREAM error codes.
// Usage: node refuse-stall-server.mjs <fixtures dir>
// Prints the bound port, then "retry-received" when the retry arrives.
import { readFileSync } from "node:fs";
import http2 from "node:http2";
import { join } from "node:path";

const fixtures = process.argv[2];
const server = http2.createSecureServer({
  cert: readFileSync(join(fixtures, "server.pem")),
  key: readFileSync(join(fixtures, "server.key")),
});

let requests = 0;
server.on("stream", (stream) => {
  const n = ++requests;
  stream.on("error", () => {});
  if (n === 1) {
    stream.close(http2.constants.NGHTTP2_REFUSED_STREAM);
    return;
  }
  stream.resume();
  console.log("retry-received");
  // Stall: never respond; the client's original deadline must cancel this.
});

server.listen(0, "127.0.0.1", () => console.log(server.address().port));
process.stdin.on("end", () => process.exit(0));
process.stdin.resume();
