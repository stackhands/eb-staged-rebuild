The long path test runs its own Zig child and waits for it to start.
The test can check both an open file and a running executable on hosts
where the system sleep command exits when its path exceeds one page.
