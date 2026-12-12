CI downloads Apple's Depth Anything V2 Small (F16, Apache-2.0) from
huggingface.co/apple/coreml-depth-anything-v2-small, compiles it with coremlcompiler
and drops DepthAnythingV2SmallF16.mlmodelc here. The app's RANGE+ mode uses it;
without it the app builds fine and simply hides RANGE+.
