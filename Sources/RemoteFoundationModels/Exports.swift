// Re-export only the `public` shared API surface from `RemoteFoundationModelsWire` so consumers
// importing `RemoteFoundationModels` get full single-import ergonomics (including under Swift 6
// `MemberImportVisibility`), while all wire-internal parser/normalizer machinery stays `package`.
@_exported public import RemoteFoundationModelsWire
