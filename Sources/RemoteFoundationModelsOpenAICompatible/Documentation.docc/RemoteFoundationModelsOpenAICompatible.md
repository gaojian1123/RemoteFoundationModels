# ``RemoteFoundationModelsOpenAICompatible``

Third-party OpenAI-compatible gateway and OpenRouter extensions for `OpenAIChatCompletionsModel` and `OpenAIResponsesModel`.

## Overview

`RemoteFoundationModelsOpenAICompatible` re-exports all shared core types and official OpenAI models without depending on Gemini, and adds explicit `.openRouter(...)` and `.compatible(...)` factories and wire variations on the non-generic `OpenAIChatCompletionsModel` and `OpenAIResponsesModel` types.

## Topics

### OpenRouter

- ``OpenRouterRegion``
- ``OpenRouterOptions``
- ``OpenRouterProviderPreferences``
- ``OpenRouterProviderPreferences/DataCollection``
- ``OpenRouterProviderPreferences/Quantization``
- ``OpenRouterProviderPreferences/Sort``
- ``OpenRouterProviderPreferences/Sort/Strategy``
- ``OpenRouterProviderPreferences/Sort/Partition``
- ``OpenRouterPerformanceThreshold``
- ``OpenRouterPercentileCutoffs``
- ``OpenRouterMaxPrice``
- ``OpenRouterRoutingVariant``
- ``OpenRouterRouter``
- ``OpenRouterModelID``

### Gateway Options

- ``OpenAICompatibleSchemaOptions``
- ``OpenAICompatibleSchemaOptions/ConstraintEncoding``
- ``OpenAIChatCompletionsModel/CompatibleOptions``
- ``OpenAIChatCompletionsModel/CompatibleOptions/ReasoningDialect``
- ``OpenAIChatCompletionsModel/CompatibleOptions/ReasoningReplay``
- ``OpenAIResponsesModel/CompatibleOptions``
