#!/bin/sh
# data_objects 0.10.17 references Fixnum, removed in Ruby 3.2, so it fails to
# load. Same fix as pentoo's data_objects-fixnum2integer.patch.
set -e
dir=$(bundle info --path data_objects)
grep -rl '\bFixnum\b' "$dir/lib" | xargs -r sed -i 's/\bFixnum\b/Integer/g'
! grep -rq '\bFixnum\b' "$dir/lib"
