const configuredDownloadURL = import.meta.env.VITE_DOWNLOAD_URL?.trim();
const releasesURL = "https://github.com/lindaifeng/MacLunach/releases/latest";

export const siteConfig = {
  downloadURL: configuredDownloadURL || releasesURL,
  hasExternalDownload: true,
  version: import.meta.env.VITE_APP_VERSION?.trim() || "v1.0.0",
  minimumSystem: "macOS 14.0+",
};
