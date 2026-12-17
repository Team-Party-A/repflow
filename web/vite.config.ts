import { defineConfig, loadEnv } from "vite";

export default defineConfig(({ command, mode }) => {
  if (command !== "serve") return {};
  const { REPFLOW_API_ORIGIN } = loadEnv(mode, ".", "REPFLOW_");
  return {
    server: {
      proxy: REPFLOW_API_ORIGIN
        ? { "/api/v1": { target: REPFLOW_API_ORIGIN, changeOrigin: true } }
        : undefined,
    },
  };
});
