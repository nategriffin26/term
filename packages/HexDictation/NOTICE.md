# Notices

HexDictation is a port of the iPhone dictation and cleanup in Hex
(https://github.com/anomalyco/hex, `ios/`, commit 6019293ef704560bc7084c242cd75e63eba5f10b).
Its pipeline, cleanup tagger runtime, speech engines and their tests are copied from Hex and
adapted; each ported file names the Hex file it came from.

## Hex

MIT License

Copyright (c) 2026 Christopher Langton

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.

## Models and libraries it downloads or links

- **Parakeet TDT 0.6B v2** by NVIDIA (https://huggingface.co/nvidia/parakeet-tdt-0.6b-v2),
  Creative Commons Attribution 4.0 International, downloaded on first use as FluidInference's
  Core ML conversion (https://huggingface.co/FluidInference/parakeet-tdt-0.6b-v2-coreml,
  CC BY 4.0), used unchanged.
- **Hex's cleanup tagger** (`CleanupTaggerV3.1`), a 15-state Span-CRF that Hex fine-tuned from
  jhu-clsp's ettin-encoder-32m (https://huggingface.co/jhu-clsp/ettin-encoder-32m), downloaded on
  first use from https://github.com/anomalyco/hex/releases/tag/model-cleanup-tagger-3 while Clean
  up what I say is on, Apache License 2.0 (as that release states).
- **FluidAudio** by FluidInference (https://github.com/FluidInference/FluidAudio), Apache
  License 2.0, which builds `FastClusterWrapper` from fastcluster (2-clause BSD,
  © 2011 Daniel Müllner, © Google Inc.).
