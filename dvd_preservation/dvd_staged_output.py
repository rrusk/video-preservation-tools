"""Publish validated media before its report; discard failed candidate files."""
from contextlib import contextmanager
from pathlib import Path
import os
import tempfile


@contextmanager
def staged_output(output, report):
    output, report = Path(output), Path(report)
    if output.resolve() == report.resolve():
        raise ValueError('Output and report must be different files')
    with tempfile.TemporaryDirectory(prefix='.dvd_candidate_', dir=output.parent) as directory:
        candidate = Path(directory) / output.name
        candidate_report = Path(directory) / 'validation.json'
        yield candidate, candidate_report
        if not candidate.exists():
            return
        # Both files move or neither does. Publishing media whose report was
        # never written would leave an unexplained file behind, and replacing
        # a report that does not exist raises after the media is already live.
        if not candidate_report.exists():
            raise ValueError('validated output has no report; refusing to publish')
        os.replace(candidate, output)
        os.replace(candidate_report, report)
