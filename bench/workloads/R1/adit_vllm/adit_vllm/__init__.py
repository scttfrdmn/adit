# SPDX-License-Identifier: Apache-2.0
"""vLLM general plugin: registers `--load-format adit` in every vLLM process (front end, engine core,
every worker). vLLM may call register() more than once; it must stay idempotent and cheap."""


def register():
    from vllm.model_executor.model_loader import register_model_loader

    from adit_vllm.loader import AditModelLoader

    register_model_loader("adit")(AditModelLoader)
