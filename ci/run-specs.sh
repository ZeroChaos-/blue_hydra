#!/bin/sh
# Runs inside the CI images: Ruby version gate, ruby -wc over lib/, then the specs.
cd "$(dirname "$0")/.." || exit 1

if ! ruby -e 'exit(RUBY_VERSION >= "3.3" ? 0 : 1)'; then
  echo "FAIL: Ruby $(ruby -e 'print RUBY_VERSION') is too old; the suite needs Ruby 3.3 or newer (Data.define, rantly 3.0.0)" >&2
  exit 1
fi

echo "== ruby -wc on lib/**/*.rb"
warn_out=$(mktemp) || exit 1
status=0
for f in $(find lib -name '*.rb' | sort); do
  out=$(ruby -wc "$f" 2>&1 >/dev/null)
  rc=$?
  if [ "$rc" -ne 0 ] || [ -n "$out" ]; then
    echo "$f:" >> "$warn_out"
    echo "$out" >> "$warn_out"
    status=1
  fi
done
if [ "$status" -ne 0 ]; then
  cat "$warn_out" >&2
  echo "FAIL: ruby -wc reported syntax errors or warnings" >&2
  exit 1
fi
rm -f "$warn_out"

echo "== rspec"
exec bundle exec rspec --exclude-pattern 'spec/runner_spec.rb'
