
// Called by svgo.swift. "Lossless" is ImageOptim's safe plugin list, limited to plugins that SVGO
// still enables by default; lossy is SVGO's own default preset, which keeps viewBox and <title>.
globalThis.optimizeSVG = (source, lossy) => svgoOptimize(source, {
  multipass: true,
  plugins: lossy ? ['preset-default'] : [
    'removeDoctype', 'removeXMLProcInst', 'removeComments', 'removeEditorsNSData',
    'cleanupAttrs', 'minifyStyles', 'cleanupNumericValues', 'convertColors',
    'removeNonInheritableGroupAttrs', 'removeEmptyAttrs', 'removeEmptyText', 'removeEmptyContainers',
    'moveGroupAttrsToElems',
  ],
}).data;
