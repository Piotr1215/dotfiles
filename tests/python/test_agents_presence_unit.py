from configparser import ConfigParser
from pathlib import Path


def test_presence_retries_until_dns_recovers():
    unit = ConfigParser(interpolation=None)
    unit.read(Path(__file__).resolve().parents[2] / '.config/systemd/user/agents-presence.service')
    assert unit['Unit']['StartLimitIntervalSec'] == '0'
    assert unit['Service']['Restart'] == 'always'
    assert int(unit['Service']['RestartSec']) > 0
