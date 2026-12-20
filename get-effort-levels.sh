#!/bin/bash

curl -s https://router.huggingface.co/v1/models \
| jq -r '.data[]
         | select(.id | test("Qwen3\\.|Qwen4|DeepSeek|gemma-4|Mistral.*Nano";"i"))
         | [.id, (.reasoning.supported_efforts // ["-"] | join(",")),
                 (.reasoning.default_effort // "-")] | @tsv' \
| column -t
