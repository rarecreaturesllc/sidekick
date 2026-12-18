# Local Safari and Finder smoke test

From the Sidekick checkout, run the loopback regression test, then start the fixture.

```sh
python3 -B Tests/LiveWebFixture/test_serve.py
python3 -B Tests/LiveWebFixture/serve.py
```

The server prints two lines. Copy the first line into a new private Safari window and open the second line in Finder with **Shift–Command–G**. The URL uses a new port for each run. Keep the server running. Safari must visit the initial loopback URL manually because Live rejects numeric addresses for direct navigation.

## Safari

Keep the fixture tab in the foreground. Give Live one instruction at a time and inspect the result before the next command.

| Instruction | Observable result |
| --- | --- |
| Focus the Search field | A focus outline appears in the search input. |
| Type blue | The title changes to “Search · 1 match” as you type and the only result is Blue Notebook. |
| Click Show details | The title begins with “Show details” and a disposable-data note appears. |
| Click Next page | The title begins with “Next page” and the Go back link appears. |
| Click Go back | The title begins with “Go back” and all three notes return. |

For additional searches, `field trip` matches two notes, `absent` matches none and an empty field matches all three. Use synthetic words only. A hash-pinned inline script filters results and toggles details inside the page. Search text stays in the browser. The server accepts only the three page paths and writes no request logs. The regression test uses Node when available to replay input and button events on a simulated document. The server itself requires only Python.

## Finder

Select exactly one test file, such as Blue Notebook.txt. Try **Get info on the selected file** or **Quick Look**. Verify its displayed name. Close the result before selecting Amber Calendar.txt or Mint Checklist.txt. The browser and Finder use separate data, so renaming a test file leaves the web results unchanged.

Close the disposable windows and press **Control–C** in the server terminal when finished. The server stops and removes its entire temporary folder, including any files added there. Do not move personal files into that folder.
