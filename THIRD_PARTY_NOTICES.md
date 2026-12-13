# Sources and licenses

PaperDesk is an independent implementation. It contains no Sony application code, logos or bundled firmware.

## DPT protocol

[janten/dpt-rp1-py](https://github.com/janten/dpt-rp1-py/tree/9619cd0c5151ca791ec98f8049c7afe9ef70bfa3), MIT. The public implementation and tests informed service discovery, registration transcripts (including the Java sign byte), authentication, folder traversal, multipart transfers, [document and folder deletion](https://github.com/janten/dpt-rp1-py/blob/9619cd0c5151ca791ec98f8049c7afe9ef70bfa3/dptrp1/dptrp1.py#L465-L477), opening a document and fetching screenshots. PaperDesk implements these in Swift. No Python runtime is shipped. We retain the upstream notice below for the protocol adaptations.

The group 14 parameters come from [RFC 3526 §3](https://www.rfc-editor.org/rfc/rfc3526#section-3). The Python project's separate pyDH implementation is not included.

MIT License

Copyright (c) 2018 Jan-Gerd Tenberge

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.

## BigInt

[attaswift/BigInt 5.7.0](https://github.com/attaswift/BigInt/tree/v5.7.0), MIT. SwiftPM builds and links this library for the reader's finite-field Diffie-Hellman exchange.

Copyright (c) 2016-2017 Károly Lőrentey

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
