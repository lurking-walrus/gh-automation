#!/usr/bin/env bash
# Prints what an unnarrowed `aws lambda update-function-configuration` answers
# with. The value is fake; the log guard must still withhold it and fail.
printf '{\n  "FunctionName": "fixture",\n  "Environment": {\n    "Variables": {\n      "DATABASE_URL": "fake-secret-canary"\n    }\n  }\n}\n'
