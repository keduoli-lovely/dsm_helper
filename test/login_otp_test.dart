import 'package:dsm_helper/dsm/dsm_client.dart';
import 'package:dsm_helper/dsm/models.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('信任设备状态与 did 可持久化', () {
    const server = DsmServer(
      host: '192.168.1.10',
      account: 'admin',
      trustDevice: true,
      deviceId: 'device-token-123',
    );
    final json = server.toJson();
    expect(json['trust_device'], true);
    expect(json['device_id'], 'device-token-123');

    final restored = DsmServer.fromJson(json);
    expect(restored.trustDevice, true);
    expect(restored.deviceId, 'device-token-123');

    final revoked = restored.copyWith(trustDevice: false, clearDeviceId: true);
    expect(revoked.trustDevice, false);
    expect(revoked.deviceId, isNull);
  });

  test('两步验证相关错误码需要输入动态码', () {
    expect(const DsmException(403, '').needOtp, true);
    expect(const DsmException(404, '').needOtp, true);
    expect(const DsmException(406, '').needOtp, true);
    expect(const DsmException(400, '').needOtp, false);
    expect(const DsmException(404, '').isOtpRejected, true);
  });
}
