#!/usr/bin/env bash
# Removes the whole lab. Vault dev mode is in-memory, so all POC data goes with it.
kind delete cluster --name vso-poc
