// The web bundle imports CSS for side effects. Keep these imports type-safe for
// the standalone cloud-ts TypeScript check and for bundlers that handle CSS.
declare module "*.css" {}
