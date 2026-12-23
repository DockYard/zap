Lane C cd03-tidy handoff
Fork branch lane-c-cd03, commit c412090437 (parent 63b20d1abe), src/zir_api.zig only.
1. New helper cd03InjectSlotsStruct; cd03InjectForwardReferencingSlot and cd03InjectSlotWithRawFieldBody now supply only the field-body contents.
2. Operand-past-end red now expects "an operand references instruction %1000000".
Verified: test-unit -Dtest-filter=CD-03 15/15; unfiltered 278 pass, 1 skip (needs --search-prefix zig-bootstrap/out/host -Dstatic-llvm -Dversion-string=0.16.0, else 6 crash). Worktree and caches removed.
