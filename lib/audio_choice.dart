import 'package:material_ui/material_ui.dart';

/// What the SIM phone knows about the ESP32 board.
class BoardState {
  const BoardState({
    this.found = false,
    this.bluetooth = '',
    this.wifi = '',
    this.firmware = '',
  });

  factory BoardState.fromJson(Object? json) {
    final m = json is Map ? json : const {};
    return BoardState(
      found: m['found'] == true,
      bluetooth: '${m['bluetooth'] ?? ''}',
      wifi: '${m['wifi'] ?? ''}',
      firmware: '${m['firmware'] ?? ''}',
    );
  }

  final bool found;

  /// connected, known or unpaired.
  final String bluetooth;
  final String wifi;
  final String firmware;
}

/// One of the supported call-audio modes on the SIM phone:
///  - `shizuku`: no root, no board: the shell helper started through Shizuku.
///  - `root`: direct two-way audio using root privileges on the SIM phone.
///  - `board`: ESP32 Classic Bluetooth HFP bridge (USB OTG or Wi-Fi).
class AudioChoice {
  const AudioChoice(this.value, this.title, this.icon, this.info);
  final String value;
  final String title;
  final IconData icon;

  /// What the choice does and its limits, shown from the (i) button.
  final String info;

  static const all = [
    AudioChoice(
      'shizuku',
      'بدون روت (Shizuku)',
      Icons.lock_open_outlined,
      'من غير روت ومن غير بوردة. التطبيق بيستخدم Shizuku (بيشتغل من التليفون نفسه '
          'بالـ Wireless debugging على أندرويد 11 أو أحدث) عشان يسمع صوت المتصل '
          'ويبعته لتليفونك التاني.\n\n'
          'صوتك للمتصل بيوصل بس لو تليفون الخط بيسمح بكده، وده بيختلف من موديل '
          'لموديل. لو ما وصلش، هتفضل تسمع المتصل بس.\n\n'
          'خطوات التشغيل: نزّل Shizuku، شغّله بالـ Wireless debugging، وبعدها اضغط '
          '\"طلب إذن Shizuku\" هنا.',
    ),
    AudioChoice(
      'root',
      'وضع Root',
      Icons.admin_panel_settings_outlined,
      'صوت المكالمة في الاتجاهين من تليفون الخط مباشرة بصلاحية الروت '
          '(تسمع المتصل على تليفونك التاني، ولو الجهاز بيدعم Telephony TX صوتك يوصل للمكالمة كمان)، '
          'مع لوحة الأرقام والكتم والانتظار بدون هاردوير إضافي.\n\n'
          'محتاج تليفون عليه روت (Magisk أو KernelSU).',
    ),
    AudioChoice(
      'board',
      'وضع ESP',
      Icons.memory_outlined,
      'بوردة ESP32 بتتوصل بتليفون الخط كأنها سماعة بلوتوث (HFP)، '
          'فصوت المكالمة بيعدّي عليها في الاتجاهين وتليفون الخط بيفضل ساكت.\n\n'
          'تقدر توصّلها بكابل OTG أو واي فاي، وتقدر تظبطها وتحدّثها من "إعداد بوردة ESP".',
    ),
  ];

  /// A one-line state under the choice, given the SIM phone's state.
  static String status(
    String value,
    bool root, [
    BoardState board = const BoardState(),
    bool rootGranted = false,
    bool rootTelephonyTx = false,
    String shizuku = 'not_installed',
    bool uplink = false,
  ]) => switch (value) {
    'shizuku' => switch (shizuku) {
      'ready' =>
        uplink
            ? 'جاهز · الصوت في الاتجاهين'
            : 'جاهز · بتسمع المتصل (صوتك بيوصل لو التليفون بيدعم)',
      'no_permission' => 'اضغط \"طلب إذن Shizuku\" تحت',
      'not_running' => 'Shizuku مش شغال · شغّله بالـ Wireless debugging',
      'too_old' => 'نسخة Shizuku قديمة · حدّثها',
      _ => 'Shizuku مش متثبت · نزّله الأول',
    },
    'root' =>
      !root
          ? 'مفيش روت على التليفون ده'
          : rootGranted && rootTelephonyTx
          ? 'جاهز · الصوت في الاتجاهين'
          : rootGranted
          ? 'الروت شغال · استماع فقط (جرب أثناء مكالمة لفحص Telephony TX)'
          : 'متاح · اضغط تجهيز واختبار الروت',
    'board' =>
      !board.found
          ? 'بانتظار توصيل البوردة (افتح إعداد بوردة ESP)'
          : board.bluetooth == 'connected'
          ? 'جاهزة · الصوت في الاتجاهين'
          : 'البوردة متوصلة · اربطها بالبلوتوث من إعداد ESP',
    _ => '',
  };

  static bool usable(
    String value,
    bool root, [
    BoardState board = const BoardState(),
  ]) => switch (value) {
    'shizuku' => true,
    'root' => root,
    'board' => true,
    _ => false,
  };
}
