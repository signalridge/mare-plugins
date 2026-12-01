export interface WebBuildFileEntry {
  path: string;
  size: number;
  sha256: string;
}

export interface WebBuildManifest {
  schema_version: 1;
  plugin: string;
  source_commit?: string;
  release_tag?: string;
  dist_digest: string;
  files: WebBuildFileEntry[];
}
