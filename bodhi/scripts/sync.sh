#!/bin/bash

set -ex

git add -A .
git commit -m "sync"
git push bodhi master
