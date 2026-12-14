<!--
Release notes for the next release. Add a line in the SAME commit that makes the
change. The release skill takes this file and empties it again.

What goes in: a change an operator or a writing client can see or feel. Not
dependency bumps, refactorings, tests, CI, lint fixes. If the change is reverted
before the release, delete the line.

How to write it: one line, English, the words of the API and the README. Name
what changed for the reader, not how it was built. Add "(#358)" when an issue or
a discussion drove the change. Under "Fixes", write what works now, never what
was broken.

Keep every section, an empty one included.
-->

## New features

## Improvements

- Ingest needs less memory. Once an hour it gives back the memory that a large batch left behind, about 60 MB after a collector sent its backlog.
- The dashboard has a reworked design: the SOLECTRUS colour, headings in normal case instead of capitals, numbers in the text face, and no animations.
- The dashboard opens faster, also after a long pause. Ingest counts the buffered lines as they arrive and no longer reads the whole buffer on every visit.

## Fixes

## Maintenance
