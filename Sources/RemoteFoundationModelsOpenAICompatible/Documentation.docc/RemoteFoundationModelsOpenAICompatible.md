# ``RemoteFoundationModelsOpenAICompatible``

Third-party OpenAI-compatible gateway extensions for `OpenAIChatCompletionsModel` and `OpenAIResponsesModel`.

## Overview

`RemoteFoundationModelsOpenAICompatible` re-exports all shared core types and official OpenAI models without depending on Gemini, and adds explicit `.compatible(...)` gateway factories and wire variations on the non-generic `OpenAIChatCompletionsModel` and `OpenAIResponsesModel` types.

## Topics

### Gateway Options

- ``OpenAICompatibleSchemaOptions``
- ``OpenAICompatibleSchemaOptions/ConstraintEncoding``
- ``OpenAIChatCompletionsModel/CompatibleOptions``
- ``OpenAIChatCompletionsModel/CompatibleOptions/ReasoningDialect``
- ``OpenAIChatCompletionsModel/CompatibleOptions/ReasoningReplay``
- ``OpenAIResponsesModel/CompatibleOptions``
