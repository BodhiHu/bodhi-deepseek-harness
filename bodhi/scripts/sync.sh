#!/bin/bash

set -ex

git add -A .
git commit -m "sync"
git push --no-verify bodhi master
