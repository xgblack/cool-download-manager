// Modified for CoolDownloadManager: separate Edge store packages from development identities.
import {defineConfig, PluginOption} from "vite";
import react from "@vitejs/plugin-react";
import webExtension from "@samrum/vite-plugin-web-extension";
import path from "path";
import { getManifest } from "./src/manifest/manifest";
import {getExtensionBrowserTarget, isFirefox} from "./src/utils/ExtensionInfo";
import EnvironmentPlugin from "vite-plugin-environment";
// https://vitejs.dev/config/
export default defineConfig(({mode}) => {
  const edgeStore = mode === "edge-store";
  const manifest = getManifest();
  if (edgeStore) {
    if (isFirefox()) {
      throw new Error("Edge store packages require EXTENSION_TARGET=chrome");
    }
    // Edge Add-ons assigns its own identity and rejects the development public key.
    delete manifest.key;
  }
  return {
    build:{
      outDir:`dist/${edgeStore ? "edge" : getExtensionBrowserTarget()}`
    },
    resolve: {
      alias: {
        "~": path.resolve(__dirname, "./src"),
      },
    },
    plugins: [
      react(),
      EnvironmentPlugin(['EXTENSION_TARGET']),
      webExtension({
        manifest,
      }) as PluginOption,
    ],
  };
});
