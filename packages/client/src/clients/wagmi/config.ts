import { createConfig, webSocket } from 'wagmi';
import { injected } from 'wagmi/connectors';

import { DefaultChain } from 'constants/chains';

// a local client has no VITE_RPC_WS_URL of its own, so it inherited Yominet's from the base
// .env and sent every wagmi read there. match getLocalConfig, which hardcodes the local node
const webSocketUrl =
  import.meta.env.MODE === 'development' ? 'ws://localhost:8545' : import.meta.env.VITE_RPC_WS_URL;
const wsTransport = webSocket(webSocketUrl, { timeout: 10000, retryDelay: 100, retryCount: 5 });

export const config = createConfig({
  chains: [DefaultChain],
  connectors: [injected()],
  transports: {
    // [DefaultChain.id]: httpTransport,
    [DefaultChain.id]: wsTransport,
  },
  pollingInterval: 5000, // TODO: set this with a config value
});
