| No. | Name | Arguments | Returns in rax |
|-----|------|-----------|----------------|
| 0 | exit | none | doesn't return |
| 1 | print string | rdi address, rsi length, rdx colour | nothing |
| 2 | get scratch byte | rdi offset | value |
| 3 | set scratch byte | rdi offset, rsi value | sets a scratch byte, rdi = scratch-page offset, rsi = value |
| 4 | print char | rdi character, rsi colour | Outputs a character followed by a newline, rdi = character, rsi = colour |
| 5 | increment scratch byte | rdi offset, rsi amount | new value |
| 6 | read keyboard | rdi buffer, rsi length | byte count, or all ones |
| 7 | yield | none | Scheduler.preempt_handler(stack_ptr) - next runnable task |
| 8 | open | rdi path, rsi length | descriptor, or all ones |
| 9 | read | rdi descriptor, rsi buffer, rdx length | byte count, or all ones |
| 10 | close | rdi descriptor | 0, or all ones |
| 11 | draw image | rdi x, rsi y, rdx width, r10 height, r8 buffer, r9 length | 0, or all ones |
