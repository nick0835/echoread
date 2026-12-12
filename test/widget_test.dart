import 'package:audio_book/business/utils/sp_utils.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    SPUtils.prefs = await SharedPreferences.getInstance();
  });

  test('remember password preference defaults off and persists the selection', () {
    expect(SPUtils.getRememberPassword(), isFalse);
    expect(SPUtils.getServerScheme(), 'https');
    SPUtils.saveRememberPassword(true);
    expect(SPUtils.getRememberPassword(), isTrue);
    SPUtils.saveRememberPassword(false);
    expect(SPUtils.getRememberPassword(), isFalse);
  });
}
