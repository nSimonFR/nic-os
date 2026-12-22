#!/usr/bin/env bash
# Self-sending (a photo, which stdout cannot carry). Immich is reached through
# OneCLI — HTTP_PROXY is inherited from the gateway.
exec @bin@/hermes-burgie-photo
