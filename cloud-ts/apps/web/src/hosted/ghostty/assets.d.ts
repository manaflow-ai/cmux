declare module "*.wasm.gz" {
  /** The file's address in the build. */
  const url: string;
  export default url;
}
