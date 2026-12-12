import 'package:freezed_annotation/freezed_annotation.dart';


part 'deviceInfo.freezed.dart';
part 'deviceInfo.g.dart';
@freezed
abstract class DeviceInfo with _$DeviceInfo {
  const factory DeviceInfo({
    @JsonKey(name: 'ipAddress') String? ipAddress,
    @JsonKey(name: 'clientVersion') String? clientVersion,
    @JsonKey(name: 'serverVersion') String? serverVersion,
  }) = _DeviceInfo;

  factory DeviceInfo.fromJson(Map<String, Object?> json) => _$DeviceInfoFromJson(json);
}
