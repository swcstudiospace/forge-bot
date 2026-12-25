// Origin: cosmo:cosmo-connector/src/server.mjs
// Entry point. Listens on loopback only; an HTTPS reverse proxy sits in front.
import { createApp } from './app.mjs';
import { createBridge } from './bridge.mjs';
import { loadConfig } from './config.mjs';

const config = loadConfig();
const bridge = createBridge({ socketPath: config.bridgeSocket });
bridge.start();
const server = createApp(config, { bridge }).listen(config.port, '127.0.0.1', () => {
  console.log(`Wanda connector on 127.0.0.1:${config.port}, public ${config.mcpUrl}`);
});
for (const signal of ['SIGINT', 'SIGTERM']) {
  process.on(signal, () => {
    bridge.close();
    server.close(() => process.exit(0));
    server.closeAllConnections();
  });
}
