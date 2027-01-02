# ``RemoteFoundationModels/UniformTypeIdentifiers/UTType/remoteHostedToolOutput``

The content type for a server-executed tool's activity and results.

Decode the data entry with ``HostedToolOutput`` and inspect ``HostedToolOutput/kind``
to distinguish search results, code execution, and other hosted tool activity.
Inline generated images are delivered separately as ``GeneratedImage`` entries.
