# Separate replay data from diagnostics

Apps decide which content to send, retain, share, and log. The adapters preserve provider data needed for replay, keep their own diagnostics independent of that content, and cache encoded images only while preparing one inference turn.

## Considered Options

- **Apply diagnostic redaction to replay URLs.** Removing a query can change the cited page or invalidate a signed resource. Rejecting a signed Gemini thought instead can fail an otherwise successful turn. Neither approach makes the rest of the transcript safe to log.
- **Rewrite application errors.** Rebuilding a custom transport error to edit its description breaks typed error handling. Model discovery preserves the app's error; inference maps it to a library error without quoting it.

## Consequences

- Transcripts can contain URLs with temporary credentials. The credential-free canonical origin still limits replay, but only the app knows which account owns a transcript.
- Error descriptions omit provider text and codes. Structured details and refusal explanations remain sensitive, as do raw generated content and unsupported transcript entries.
- Repeated images can reuse an encoding within a turn. Later turns re-encode retained attachments rather than sharing a process-wide copy.
