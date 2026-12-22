# Declare file inputs by representation

Model support describes what a model can consume: vision for images, UTF-8 text for decoded files, and individual formats for inline documents. Image encoding controls the outgoing bytes, not whether vision is available. Source type restrictions, consent, and file size budgets belong to the app.

`ModelSupport.fileInputs` is the only declaration of non-image file support. A dialect determines the wire representation and message roles, not a server's list of accepted document formats. A compatible gateway can accept a DOCX in a Chat Completions `file` part even when another server only accepts PDFs.

When `support` is omitted, each model initializer supplies a preset based on its official API, independent of the endpoint URL and model ID. Explicit support replaces the preset rather than merging with it, so callers can both add gateway formats and exclude unwanted ones. `ModelSupport()` itself stays protocol-neutral with no file inputs.

## Consequences

- All adapters can encode every `ModelSupport.DocumentFormat`. The client checks the declared format and file header without probing the server. A server rejection doesn't trigger a format change.
- Type queries and request preparation use the same mapping for user prompts. A PNG can be sent as JPEG, and a CSV can be sent as text. Neither implies support for uploading the original file in that format.
- [Chat Completions](https://github.com/openai/openai-python/blob/main/src/openai/types/chat/chat_completion_tool_message_param.py) accepts only text in tool messages. [Responses](https://developers.openai.com/api/docs/guides/function-calling?api-mode=responses) and [Gemini Interactions](https://aistudio.google.com/docs/function-calling) can carry images and documents in paired tool results. Reject unsupported content rather than moving it into a different role.
- A file's raw byte count doesn't predict the size of an encoded request with history. Validate the file representation before authentication, but don't infer model capabilities from a byte budget.
