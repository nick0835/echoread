import 'package:freezed_annotation/freezed_annotation.dart';


part 'setting.freezed.dart';
part 'setting.g.dart';
@freezed
abstract class Setting with _$Setting {
  const factory Setting({
    @JsonKey(name: 'coverAspectRatio') int? coverAspectRatio,
    @JsonKey(name: 'disableWatcher') bool? disableWatcher,
    @JsonKey(name: 'skipMatchingMediaWithAsin') bool? skipMatchingMediaWithAsin,
    @JsonKey(name: 'skipMatchingMediaWithIsbn') bool? skipMatchingMediaWithIsbn,
    @JsonKey(name: 'autoScanCronExpression') dynamic autoScanCronExpression,
  }) = _Setting;

  factory Setting.fromJson(Map<String, Object?> json) => _$SettingFromJson(json);
}