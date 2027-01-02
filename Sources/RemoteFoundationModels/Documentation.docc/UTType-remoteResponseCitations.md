# ``RemoteFoundationModels/UniformTypeIdentifiers/UTType/remoteResponseCitations``

The content type for a response's grouped citations.

Decode the data entry with ``ResponseCitations``. To locate a citation in the
associated response text, use ``ResponseCitations/Citation/range(in:)`` rather
than treating UTF-8 byte offsets as character indices.
