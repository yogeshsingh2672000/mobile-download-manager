import 'package:flutter_test/flutter_test.dart';
import 'package:mdm/src/media/media_runner.dart';

void main() {
  test('a site that answers with an error is not "no internet"', () {
    expect(friendlyMediaError('ERROR: [generic] Unable to download webpage: HTTP Error 403: Forbidden'),
        startsWith('The website refused the download (HTTP 403).'));
    expect(friendlyMediaError('ERROR: [generic] Unable to download webpage: HTTP Error 404: Not Found'),
        'This link no longer exists (HTTP 404).');
    expect(friendlyMediaError('ERROR: [generic] Unable to download webpage: <urlopen error timed out>'),
        'Could not reach the website. Check the internet connection.');
  });
}
