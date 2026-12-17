// Frozen from huggingface.co/api/models/<repo>?blobs=true.
// LFS SHA-256 comes from the repository manifest. For small files we checked
// the Git blob ID and computed SHA-256 over the bytes at the pinned revision.
// Only data and the chat template are installed. No Python or remote model code.
extension ModelDownload {
  static let gemma26B = ModelDownload(
    repo: "mlx-community/gemma-4-26b-a4b-it-4bit", revision: "0d77464eeb233a2da68ebf9d7dc4edaac7db956d",
    hasAudio: false, files: [
      File(name: "generation_config.json", bytes: 208,
           sha256: "d4226bbe3117d2d253ba4609720ba82c6c4ce4627a9a6ae05387c78983ac03de"),
      File(name: "processor_config.json", bytes: 1316,
           sha256: "de3e580aebdc98272d4c4547daffe6525fcbae18a83a0e0bcf0d7444d4ee6f37"),
      File(name: "tokenizer_config.json", bytes: 2740,
           sha256: "080d9e1aff284e2f6043889cd05367966f7c7b80e025fbc0b06745e218158656"),
      File(name: "config.json", bytes: 12180,
           sha256: "419e13a27ec359654c1ce7dd06d1a87149fd07d0c8af9f770494185e62e1b2ba"),
      File(name: "chat_template.jinja", bytes: 17466,
           sha256: "36e3a42e5cf14cd0020e72d92e1fdd9970f59b82170e421f0cbe1bb42bead3f0"),
      File(name: "model.safetensors.index.json", bytes: 176940,
           sha256: "bf198c9f5ea6462addca1966e5dd669c407537a876e82cf06db9084c5c850b13"),
      File(name: "tokenizer.json", bytes: 32169626,
           sha256: "cc8d3a0ce36466ccc1278bf987df5f71db1719b9ca6b4118264f45cb627bfe0f"),
      File(name: "model-00003-of-00003.safetensors", bytes: 4657658867,
           sha256: "bc607486deb1de5bc7e459932fda5c776a4f816b368feaa661bab8cfbb47e567"),
      File(name: "model-00001-of-00003.safetensors", bytes: 5320218487,
           sha256: "683f420ee09550b8027bf0335c4202e196b37eb520b60a4bcbe8690b9e388c07"),
      File(name: "model-00002-of-00003.safetensors", bytes: 5363328422,
           sha256: "feab2873c2976fb7ed666f8462549564a29409364388e0c8f6b015729d165e15"),
    ])
  static let gemmaE4B = ModelDownload(
    repo: "mlx-community/gemma-4-e4b-it-4bit", revision: "475b9088d29754a3379866cf5aeb6b41acd313c2",
    hasAudio: true, files: [
      File(name: "generation_config.json", bytes: 208,
           sha256: "d4226bbe3117d2d253ba4609720ba82c6c4ce4627a9a6ae05387c78983ac03de"),
      File(name: "processor_config.json", bytes: 1316,
           sha256: "de3e580aebdc98272d4c4547daffe6525fcbae18a83a0e0bcf0d7444d4ee6f37"),
      File(name: "tokenizer_config.json", bytes: 2740,
           sha256: "080d9e1aff284e2f6043889cd05367966f7c7b80e025fbc0b06745e218158656"),
      File(name: "config.json", bytes: 6628,
           sha256: "780ccb3a514a5f1ced161d383f948fc22eca9b84b752ca19494f625bd9bad7a6"),
      File(name: "chat_template.jinja", bytes: 17336,
           sha256: "2f1b4d75d067bae3fe44e676721c7f077d243bc007156cb9c2f8b5836613d082"),
      File(name: "model.safetensors.index.json", bytes: 240961,
           sha256: "f8accac59ee7efe87e0c298c854610b262c3cadd477407503147c71209ff0093"),
      File(name: "tokenizer.json", bytes: 32169626,
           sha256: "cc8d3a0ce36466ccc1278bf987df5f71db1719b9ca6b4118264f45cb627bfe0f"),
      File(name: "model.safetensors", bytes: 5146800534,
           sha256: "932b8271fc3fe65adcc78b96c10c6268bbfb13e8f67d1358727c0d6ee97e1eff"),
    ])
  static let gemmaE2B = ModelDownload(
    repo: "mlx-community/gemma-4-e2b-it-4bit", revision: "238767527555cb75a05732a84dff5d6ba0dd6809",
    hasAudio: true, files: [
      File(name: "generation_config.json", bytes: 208,
           sha256: "d4226bbe3117d2d253ba4609720ba82c6c4ce4627a9a6ae05387c78983ac03de"),
      File(name: "processor_config.json", bytes: 1316,
           sha256: "de3e580aebdc98272d4c4547daffe6525fcbae18a83a0e0bcf0d7444d4ee6f37"),
      File(name: "tokenizer_config.json", bytes: 2740,
           sha256: "080d9e1aff284e2f6043889cd05367966f7c7b80e025fbc0b06745e218158656"),
      File(name: "config.json", bytes: 6395,
           sha256: "6397cb6eca41b911d1dcab74e17941351057bd759284052a2331918ff6f9246c"),
      File(name: "chat_template.jinja", bytes: 17336,
           sha256: "2f1b4d75d067bae3fe44e676721c7f077d243bc007156cb9c2f8b5836613d082"),
      File(name: "model.safetensors.index.json", bytes: 218323,
           sha256: "edb157dbf495e23f37377af4a628a9ad13c4ee7937f93ccb36ec9e9a19940f16"),
      File(name: "tokenizer.json", bytes: 32169626,
           sha256: "cc8d3a0ce36466ccc1278bf987df5f71db1719b9ca6b4118264f45cb627bfe0f"),
      File(name: "model.safetensors", bytes: 3550670554,
           sha256: "038e39a37a7667373d2c3991375446b10c96ae1d717a68674870343db376b76e"),
    ])
}
