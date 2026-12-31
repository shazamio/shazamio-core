# shazamio-core

Documentation: <https://shazamio.github.io/shazamio-core/>
<!-- --8<-- [start:intro] -->

Audio fingerprinting for Shazam, written in Rust and exposed to Python.

It turns an audio file, or its bytes, into the signature Shazam's endpoint accepts. It does not talk to Shazam itself: [ShazamIO](https://github.com/shazamio/ShazamIO) is the client that sends the signature and reads the answer back.

## Install

```sh
pip install shazamio-core
```

Or with [uv](https://docs.astral.sh/uv/):

```sh
uv add shazamio-core
```

Python 3.11 and newer. Prebuilt wheels:

| Platform                                     | CPython 3.11+ (`abi3`) | Free-threaded CPython 3.14t, 3.15t+ | PyPy 3.11, 3.12 |
|----------------------------------------------|------------------------|-------------------------------------|-----------------|
| Linux `x86_64`, `aarch64` (`manylinux_2_28`) | yes                    | yes                                 | yes             |
| Linux `riscv64` (`manylinux_2_34`)           | yes                    | yes                                 | no              |
| Linux `x86_64`, `aarch64` (`musllinux_1_2`)  | yes                    | yes                                 | no              |
| Linux `riscv64` (`musllinux_1_2`)            | yes                    | yes                                 | no              |
| macOS `x86_64` (10.12+), `arm64` (11.0+)     | yes                    | yes                                 | no              |
| Windows `win_amd64`, `win32`                 | yes                    | yes                                 | no              |

On a free-threaded build the import leaves the GIL off, and one `Recognizer` can be shared by threads that each run their own event loop.

Everything else builds from the source distribution, which needs a Rust toolchain 1.87 or newer, CMake and a C compiler. `libopus` is built from vendored sources rather than linked against a system copy, so without CMake the build stops on `is 'cmake' not installed?`.

<!-- --8<-- [end:intro] -->

## Usage
<!-- --8<-- [start:usage] -->

Both entry points return an `asyncio.Future` rather than a coroutine, so they need a running event loop at the call and the work starts there rather than at the `await`. `await`, `asyncio.ensure_future` and `asyncio.gather` all accept what they return; `asyncio.create_task` takes a coroutine alone and rejects it. Cancelling one drops its result but not its work: the decode runs to the end on a worker thread, and later calls are unaffected.

```python
import asyncio
from pathlib import Path

from shazamio_core import Recognizer


async def main() -> None:
    recognizer = Recognizer()

    from_path = await recognizer.recognize_path("track.mp3")
    from_bytes = await recognizer.recognize_bytes(Path("track.mp3").read_bytes())

    print(from_path.signature.uri == from_bytes.signature.uri)


asyncio.run(main())
```

`recognize_path` accepts a `str` or an `os.PathLike[str]`. A `__fspath__` returning `bytes` is rejected.

### What comes back

Both return a `Signature`:

| Field               | Meaning                                                                                       |
|---------------------|-----------------------------------------------------------------------------------------------|
| `signature.uri`     | the fingerprint itself, base64 inside a `data:audio/vnd.shazam.sig` URI                       |
| `signature.samples` | duration of the analysed segment in milliseconds                                              |
| `timestamp`         | when the signature was produced, in epoch milliseconds                                        |
| `timezone`          | a fixed value the request envelope carries. It is not read from the machine and means nothing |

Every field above is read only: assigning to one raises `AttributeError`. Neither class can be built by hand: `Signature()` raises `TypeError`.

The URI is the part a client sends on:

```
data:audio/vnd.shazam.sig;base64,gCX+ypQoAnWcBQAAAJwRlAAAAAA...
```

### How much audio is analysed

Twelve seconds by default, taken from the middle of the file. A file shorter than the segment is used whole. Audio is converted to mono and downsampled to 16 kHz before analysis, whatever it started as.

`Recognizer` holds the default for every call; a `SearchParams` passed to one call
replaces it for that call only, so one recognizer serves both lengths:

```python
import asyncio

from shazamio_core import Recognizer, SearchParams


async def main() -> None:
    recognizer = Recognizer(segment_duration_seconds=5)

    signature = await recognizer.recognize_path(
        "track.mp3",
        SearchParams(segment_duration_seconds=8),
    )

    print(signature.signature.samples)


asyncio.run(main())
```

`SearchParams` wins where both are given, its own default included: a bare
`SearchParams()` analyses 12 seconds, not the recognizer's 5. The duration must be
at least 1 and at most 4294967295, and any other int raises `ValueError`. A value at
or above the length of the file analyses it whole, whatever the value.

Shazam returns no matches for a segment of 15 seconds or more:
https://github.com/shazamio/ShazamIO/issues/150

### Errors

Anything the decoder cannot use raises `SignatureError`, and the message opens with the input that failed: the path for `recognize_path`, `the byte payload` for `recognize_bytes`.

| Given                                                | Message                                                                                         |
|------------------------------------------------------|-------------------------------------------------------------------------------------------------|
| a path that is not there                             | `<input>: No such file or directory (os error 2)`                                               |
| a stream nothing in this build reads, a directory included | `<input>: unsupported feature: no reader in this build recognises the stream`              |
| an MP4 or Matroska file holding a codec this build cannot decode | `<input>: unsupported feature: the stream carries no track with a codec this build can decode` |
| a stream a reader recognises and then refuses: a WAV, AIFF-C or CAF file holding a codec it does not take, a cut MP4 whose `moov` atom follows the audio, a cut Matroska file, an Ogg file read from past its first page, an MP3 behind an ID3v2 tag it does not take | the reader's reason, such as `<input>: unsupported feature: wav: unsupported wave format` or `isomp4: missing moov atom` |
| a recording cut before its audio, or a cut AIFF or CAF file | `<input>: unexpected end of file`                                                          |
| a WAV, FLAC or MP3 file cut inside its first block or frame of audio | `<input>: malformed stream: the stream carries no decodable audio`                              |

A recording cut short is fingerprinted from what is left, since Shazam needs only a few seconds of it, and so is a WAV stream piped out of `ffmpeg -f wav -`, which declares a length it never reaches. Three cases are still refused. A cut before the first whole block, frame or page of audio leaves nothing to fingerprint. WAV, FLAC and MP3 report that the stream carries no decodable audio when the cut falls inside the first block or frame of audio, and an unexpected end of file when it falls earlier, inside the file's headers, an ID3 tag or the 6-byte header of the first FLAC frame; an MP3 cut inside the information frame its encoder writes before the audio reports that no reader recognises the stream. Ogg and Opus report an unexpected end of file, and ADTS that no reader recognises the stream. AIFF and CAF readers skip over the audio while opening the file, so a cut anywhere fails there. Matroska and an MP4 whose `moov` atom follows the audio fail before decoding starts too, as the table above shows. An MP4 with `moov` in front fails while decoding, with `malformed stream: isomp4: no atom pending read`, and a fragmented MP4 reports that the stream carries no decodable audio. A chained Ogg file cut inside a later link loses what was read of that link, which is a bug in `symphonia`. A frame whose length field is damaged runs out of bytes the same way a cut does, so an AAC stream with such a frame is fingerprinted up to it rather than refused.

What follows the input is `symphonia`'s wording, or the operating system's, and differs between platforms.

An argument of the wrong type raises `TypeError` instead, and raises it at the call rather than on the `await`, so nothing is scheduled.

A panic inside the extension is a bug here rather than bad input. It raises `RustPanic`, an `Exception` subclass the package does not export, on the `await`, with the panic message after `rust future panicked: `.

```python
import asyncio

from shazamio_core import Recognizer, SignatureError


async def main() -> None:
    try:
        await Recognizer().recognize_path("not-audio.txt")
    except SignatureError as error:
        print(error)


asyncio.run(main())
```

<!-- --8<-- [end:usage] -->

## Formats
<!-- --8<-- [start:formats] -->

Decoding goes through [`symphonia`](https://github.com/pdeljanov/Symphonia) with every codec and container it ships enabled, and resampling to mono 16 kHz through [`rubato`](https://github.com/HEnquist/rubato). Opus is the one codec `symphonia` has no decoder for, so it goes through [`libopus`](https://github.com/SpaceManiac/opus-rs), which is compiled into the wheel rather than loaded from the system. Nothing is shelled out to, so no external binary has to be installed.

That leaves these codecs, each one probed through the public API in the container named beside it:

| Codec  | Probed in      | In the test suite |
|--------|----------------|-------------------|
| AAC    | ADTS           | yes               |
| ADPCM  | WAV            | yes               |
| ALAC   | MP4            | yes               |
| FLAC   | FLAC           | yes               |
| MP1    | not probed     |                   |
| MP2    | MPEG           | yes               |
| MP3    | MPEG           | yes               |
| Opus   | Ogg            | yes               |
| PCM    | WAV, AIFF, CAF | yes               |
| Vorbis | Ogg            | yes               |

MP1 is the one row taken from what `symphonia` registers rather than from a run: nothing here encodes it. HE-AAC and HE-AACv2 are fingerprinted from the AAC-LC core inside them, since `symphonia` decodes neither SBR nor PS. The core carries the lower frequencies, and at a low bitrate or sample rate it can stop inside 3500 to 5500 Hz, the top band the fingerprint reads, which leaves that band with fewer peaks. The containers recognised are ADTS, AIFF, CAF, FLAC, Matroska and WebM, MP4, MPEG, Ogg and WAV, and the test suite runs on Linux, macOS and Windows.

Anything else raises `SignatureError`, and a container from that list is no guarantee: what has to be decodable is the codec inside it. The three refusals differ in how far the file gets:

| Refused          | Fails as                                        | Why                                     |
|------------------|-------------------------------------------------|-----------------------------------------|
| AC-3 in Matroska | `no track with a codec this build can decode`   | the container is read, the codec is not |
| WMA in ASF       | `no reader in this build recognises the stream` | there is no ASF demuxer at all          |
| GSM in WAV       | `wav: unsupported wave format`                  | the reader refuses the codec as it opens the file |

Windows Media Audio decoded in earlier releases through an `ffmpeg` fallback that has since been removed.

<!-- --8<-- [end:formats] -->

## Development

Setting up a checkout, what to run before a pull request and how commits are shaped: [`CONTRIBUTING.md`](CONTRIBUTING.md).

## License

MIT. See [LICENSE](LICENSE).

Releases up to and including 2.0.0 contain code from
[SongRec](https://github.com/marin-m/SongRec/tree/50b72aab457718fd0b2a814aa002149cea37453a),
which is licensed under GPL-3.0-or-later
([`Cargo.toml`](https://github.com/marin-m/SongRec/blob/50b72aab457718fd0b2a814aa002149cea37453a/Cargo.toml#L3)):
the spectrum and peak picking, the signature encoder, the request builder and the Hann
window table in `src/fingerprinting/`, so redistributing those releases is subject to
GPL-3.0-or-later. Later releases replace that code with code written for this crate,
and keep only what interoperability with Shazam requires: the signature format, the
algorithm's parameters, the timezone value the request declares and the 12 second
default segment.

The wheel statically links its Rust dependencies, so the terms in
[THIRD-PARTY-NOTICES.md](THIRD-PARTY-NOTICES.md) apply to it as well. That file
says how it is generated; `just licenses-check` fails once a dependency change
has left it behind.
