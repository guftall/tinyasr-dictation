# Third-party notices

## TinyASR

This independent macOS application uses [dkaraush/tinyasr](https://github.com/dkaraush/tinyasr/tree/70ba462fabf7683f1da0252f8223a94396aca4f6). Its [license statement](https://github.com/dkaraush/tinyasr/blob/70ba462fabf7683f1da0252f8223a94396aca4f6/README.md#license) covers both the engine and files in its models directory under GNU GPL version 3 or later. See LICENSE. The build links the unmodified Rust static library and unpacks the English/Russian/Ukrainian model and Silero VAD. The app can fetch additional recognizers, including English/Persian, directly from that repository. The source distribution includes no weights or datasets.

Upstream credits [ESPnet YODAS v3](https://huggingface.co/datasets/espnet/yodas3) as the primary training corpus and identifies the original audio as [CC BY 3.0](https://creativecommons.org/licenses/by/3.0/). Consult the dataset card for source attribution. Upstream credits [kotib.ai](https://kotib.ai/) for collaboration on the Uzbek model.

## Silero VAD

The voice activity detector comes from [Silero VAD](https://github.com/snakers4/silero-vad), distributed through TinyASR as silero_vad.onnx.gz. Copyright (c) 2020-present Silero Team. See LICENSE-SILERO for the complete [MIT notice](https://github.com/snakers4/silero-vad/blob/master/LICENSE).

## Local API

The server uses SwiftNIO, Swift Atomics, Swift Collections and Swift System. Exact versions and source URLs are in Server/Package.resolved. The application bundles the packages’ license files and SwiftNIO’s notice, including attribution for its dependencies, along with the llhttp and SHA-1 notices. OpenAI compatibility describes the request and response formats. The app does not bundle an OpenAI client or send audio to OpenAI.
