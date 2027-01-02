# ``RemoteFoundationModels/OpenAIChatCompletionsModel/support``

The model's declared features, file inputs, and data outputs.

The default is ``ModelSupport/openAIChatCompletions``. It includes WAV and MP3 inputs
in user prompts, but tool results can contain only text. To request spoken output,
configure ``OpenAIChatCompletionsModel/Options/audio`` or override it for one turn.

See <doc:ImageAndFileAttachments> and <doc:DataEntriesAndHostedTools>.
