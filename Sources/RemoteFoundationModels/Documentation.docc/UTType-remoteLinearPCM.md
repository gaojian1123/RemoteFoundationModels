# ``RemoteFoundationModels/UniformTypeIdentifiers/UTType/remoteLinearPCM``

The content type for raw linear PCM audio without a container header.

Use ``GeneratedAudio`` to read the bytes, sample rate, and channel count.
Call ``GeneratedAudio/wavData()`` to wrap the samples in a WAV container without
changing the original bytes.
