# OpenRouter: `ProviderPreferences` with structured output

Branch: `fix/open-router-provider-preferences`

## What changed

`OpenRouter::Transforms.normalize_params` builds a new `provider` hash with
`require_parameters: true` instead of writing into the one it was given.

## What was tested

`test/providers/open_router/transforms_test.rb`. A `ProviderPreferences`
object with `response_format: { type: :json_object }` raised `NoMethodError`
before. The request body was also checked with a stubbed HTTP call. No live
request was made.

## Still open

Nothing known.
