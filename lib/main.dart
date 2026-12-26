import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter_blue_plus/flutter_blue_plus.dart';
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:wakelock_plus/wakelock_plus.dart';

final messenger = GlobalKey<ScaffoldMessengerState>();
final store = Store();

void toast(String text) => messenger.currentState?.showSnackBar(SnackBar(content: Text(text)));

String two(int v) => v.toString().padLeft(2, '0');
String date(DateTime t) => '${two(t.day)}.${two(t.month)}.${t.year}';
String clock(DateTime t) => '${two(t.hour)}:${two(t.minute)}:${two(t.second)}';

enum Link { off, connecting, on, reconnecting }

const linkText = {
  Link.off: 'Отключен',
  Link.connecting: 'Подключение...',
  Link.on: 'Подключен',
  Link.reconnecting: 'Переподключение...',
};

class Sensor {
  Sensor(this.id, this.name, this.color);
  final String id;
  String name;
  final int color;
  int hr = 0;
  int? battery;
  Link link = Link.off;
  bool enabled = false;
  int run = 0;
  final history = <int>[];
  Map<String, dynamic> toJson() => {'id': id, 'name': name, 'color': color};
}

class Store extends ChangeNotifier {
  final sensors = <Sensor>[];
  final rows = <List<String>>[];
  late Directory dir;
  late SharedPreferences prefs;
  int interval = 1;
  File? csv;
  Timer? timer;
  List<Sensor> columns = [];
  DateTime? emptySince;
  String logStatus = '';

  Future<void> load() async {
    prefs = await SharedPreferences.getInstance();
    dir = await getExternalStorageDirectory() ?? await getApplicationDocumentsDirectory();
    interval = prefs.getInt('interval') ?? 1;
    for (final e in jsonDecode(prefs.getString('sensors') ?? '[]')) {
      final s = Sensor(e['id'], e['name'], e['color']);
      sensors.add(s);
      connect(s);
    }
    notifyListeners();
  }

  void save() {
    prefs.setString('sensors', jsonEncode(sensors));
    notifyListeners();
  }

  void add(String id, String name) {
    if (sensors.any((s) => s.id == id)) return;
    final hue = (sensors.length * 0.6180339887498949) % 1.0;
    final s = Sensor(id, name, HSVColor.fromAHSV(1, hue * 360, 0.75, 1).toColor().value);
    sensors.add(s);
    save();
    connect(s);
  }

  Future<void> connect(Sensor s) async {
    final run = ++s.run;
    s.enabled = true;
    final device = BluetoothDevice.fromId(s.id);
    var lost = false;
    bool alive() => s.enabled && s.run == run;
    while (alive()) {
      s.link = lost ? Link.reconnecting : Link.connecting;
      notifyListeners();
      final subs = <StreamSubscription>[];
      try {
        await device.connect(timeout: const Duration(seconds: 10), mtu: null);
        final services = await device.discoverServices();
        final chars = services.expand((v) => v.characteristics).toList();
        BluetoothCharacteristic? find(String id) {
          for (final c in chars) {
            if (c.uuid == Guid(id)) return c;
          }
          return null;
        }

        final heart = find('2a37')!;
        subs.add(heart.onValueReceived.listen((d) => onHeart(s, d)));
        await heart.setNotifyValue(true);
        if (!alive()) throw Exception();
        s.link = Link.on;
        lost = false;
        notifyListeners();

        final battery = find('2a19');
        if (battery != null) {
          subs.add(battery.onValueReceived.listen((d) => onBattery(s, d)));
          try {
            await battery.read();
            await battery.setNotifyValue(true);
          } catch (_) {}
        }
        var tick = 0;
        while (alive() && device.isConnected) {
          await Future.delayed(const Duration(seconds: 1));
          if (++tick % 30 == 0 && battery != null) {
            try {
              await battery.read();
            } catch (_) {}
          }
        }
      } catch (_) {}
      for (final sub in subs) {
        await sub.cancel();
      }
      final takenOver = sensors.any((o) => o.id == s.id && o.enabled && (o != s || s.run != run));
      if (!takenOver) {
        try {
          await device.disconnect();
        } catch (_) {}
      }
      if (!alive()) return;
      if (s.link == Link.on) {
        lost = true;
        toast('Связь потеряна с датчиком «${s.name}». Переподключаюсь...');
      }
      s.hr = 0;
      s.battery = null;
      s.link = lost ? Link.reconnecting : Link.connecting;
      notifyListeners();
      await Future.delayed(const Duration(seconds: 5));
    }
  }

  void onHeart(Sensor s, List<int> d) {
    if (d.length < 2) return;
    var hr = d[1];
    if (d[0] & 1 == 1) {
      if (d.length < 3) return;
      hr |= d[2] << 8;
    }
    if (hr < 20 || hr > 250) return;
    s.hr = hr;
    s.history.add(hr);
    if (s.history.length > 120) s.history.removeAt(0);
    notifyListeners();
  }

  void onBattery(Sensor s, List<int> d) {
    if (d.isEmpty || d[0] > 100) return;
    s.battery = d[0];
    notifyListeners();
  }

  Future<void> disconnect(Sensor s) async {
    s.enabled = false;
    s.link = Link.off;
    s.hr = 0;
    s.battery = null;
    notifyListeners();
    try {
      await BluetoothDevice.fromId(s.id).disconnect(queue: false);
    } catch (_) {}
  }

  void remove(Sensor s) {
    disconnect(s);
    sensors.remove(s);
    save();
  }

  File txt(String name) => File('${dir.path}/${name.replaceAll(RegExp(r'[\\/:*?"<>|]'), '_')}.txt');

  void rename(Sensor s, String name) {
    if (name.isEmpty) return;
    final old = txt(s.name);
    if (old.existsSync()) old.renameSync(txt(name).path);
    s.name = name;
    save();
  }

  void setInterval(int v) {
    interval = v;
    prefs.setInt('interval', v);
    if (csv != null) schedule();
    notifyListeners();
  }

  void schedule() {
    timer?.cancel();
    timer = Timer.periodic(Duration(seconds: interval), (_) => logTick());
  }

  void startLog() {
    if (sensors.isEmpty) return toast('Сначала добавь датчик');
    final t = DateTime.now();
    final stamp = '${t.year}${two(t.month)}${two(t.day)}_${two(t.hour)}${two(t.minute)}${two(t.second)}';
    columns = List.of(sensors);
    rows.clear();
    emptySince = null;
    csv = File('${dir.path}/журнал_$stamp.csv');
    csv!.writeAsStringSync('\uFEFFДата;Время;${columns.map((s) => s.name.replaceAll(';', ' ')).join(';')}\r\n');
    logStatus = 'Запись активна';
    WakelockPlus.enable();
    schedule();
    notifyListeners();
  }

  void stopLog([String status = 'Запись остановлена']) {
    timer?.cancel();
    csv = null;
    logStatus = status;
    WakelockPlus.disable();
    notifyListeners();
  }

  void logTick() {
    final t = DateTime.now();
    final row = [date(t), clock(t), ...columns.map((s) => s.link == Link.on ? '${s.hr}' : '')];
    csv!.writeAsStringSync('${row.join(';')}\r\n', mode: FileMode.append);
    rows.insert(0, row);
    if (rows.length > 20) rows.removeLast();
    final connected = sensors.where((s) => s.link == Link.on);
    for (final s in connected) {
      txt(s.name).writeAsStringSync('${s.hr}');
    }
    if (connected.isNotEmpty) {
      emptySince = null;
      logStatus = 'Запись активна';
    } else {
      emptySince ??= t;
      logStatus = 'Нет датчиков, остановлю через 30 сек';
      if (t.difference(emptySince!).inSeconds >= 30) return stopLog('Запись остановлена: нет датчиков');
    }
    notifyListeners();
  }

  Future<void> share() async {
    final files = dir.listSync().whereType<File>().where((f) => f.path.endsWith('.csv')).toList()
      ..sort((a, b) => b.lastModifiedSync().compareTo(a.lastModifiedSync()));
    if (files.isEmpty) return toast('Журналов пока нет');
    await Share.shareXFiles([XFile(files.first.path)]);
  }
}

void main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await store.load();
  runApp(MaterialApp(
    title: 'XOSS Heart Monitor',
    scaffoldMessengerKey: messenger,
    theme: ThemeData.dark(useMaterial3: true),
    home: const Home(),
  ));
}

class Home extends StatelessWidget {
  const Home({super.key});

  void open(BuildContext context, Widget page) =>
      Navigator.push(context, MaterialPageRoute(builder: (_) => page));

  Future<void> rename(BuildContext context, Sensor s) async {
    final input = TextEditingController(text: s.name);
    final name = await showDialog<String>(
      context: context,
      builder: (c) => AlertDialog(
        title: const Text('Переименовать'),
        content: TextField(controller: input, autofocus: true),
        actions: [TextButton(onPressed: () => Navigator.pop(c, input.text.trim()), child: const Text('OK'))],
      ),
    );
    if (name != null) store.rename(s, name);
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: store,
      builder: (context, _) => Scaffold(
        appBar: AppBar(title: const Text('XOSS Monitor'), actions: [
          IconButton(icon: const Icon(Icons.monitor_heart), onPressed: () => open(context, const Monitor())),
          IconButton(icon: const Icon(Icons.share), onPressed: store.share),
          IconButton(icon: const Icon(Icons.add), onPressed: () => open(context, const Scan())),
        ]),
        body: ListView(padding: const EdgeInsets.all(8), children: [
          if (store.sensors.isEmpty) const Padding(padding: EdgeInsets.all(24), child: Text('Нажми + и выбери датчик')),
          for (final s in store.sensors)
            Card(
              child: ListTile(
                leading: Text(s.link == Link.on && s.hr > 0 ? '${s.hr}' : '---',
                    style: TextStyle(fontSize: 30, color: Color(s.color))),
                title: Text(s.name),
                subtitle: Text('${linkText[s.link]}${s.battery == null ? '' : ' · ${s.battery}%'}'),
                trailing: PopupMenuButton<void Function()>(
                  onSelected: (f) => f(),
                  itemBuilder: (_) => [
                    PopupMenuItem(
                        value: () => s.enabled ? store.disconnect(s) : store.connect(s),
                        child: Text(s.enabled ? 'Отключить' : 'Подключить')),
                    PopupMenuItem(value: () => rename(context, s), child: const Text('Переименовать')),
                    PopupMenuItem(value: () => store.remove(s), child: const Text('Удалить')),
                  ],
                ),
              ),
            ),
          const Divider(),
          Row(children: [
            FilledButton(
                onPressed: store.csv == null ? store.startLog : store.stopLog,
                child: Text(store.csv == null ? 'Начать запись' : 'Остановить')),
            const Spacer(),
            const Text('Интервал, с  '),
            DropdownButton<int>(
              value: store.interval,
              items: [for (final v in [1, 2, 5, 10, 30, 60]) DropdownMenuItem(value: v, child: Text('$v'))],
              onChanged: (v) => store.setInterval(v!),
            ),
          ]),
          Text(store.logStatus),
          if (store.rows.isNotEmpty)
            SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: DataTable(
                columns: [
                  for (final h in ['Дата', 'Время', ...store.columns.map((s) => s.name)]) DataColumn(label: Text(h))
                ],
                rows: [
                  for (final r in store.rows) DataRow(cells: [for (final v in r) DataCell(Text(v))])
                ],
              ),
            ),
        ]),
      ),
    );
  }
}

class Scan extends StatefulWidget {
  const Scan({super.key});
  @override
  State<Scan> createState() => _ScanState();
}

class _ScanState extends State<Scan> {
  @override
  void initState() {
    super.initState();
    scan();
  }

  Future<void> scan() async {
    try {
      await FlutterBluePlus.turnOn();
      await FlutterBluePlus.startScan(timeout: const Duration(seconds: 10));
    } catch (e) {
      toast('Поиск не запустился: $e');
    }
  }

  @override
  void dispose() {
    FlutterBluePlus.stopScan();
    super.dispose();
  }

  bool heart(ScanResult r) => r.advertisementData.serviceUuids.contains(Guid('180d'));

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
          title: const Text('Поиск датчиков'),
          actions: [IconButton(icon: const Icon(Icons.refresh), onPressed: scan)]),
      body: StreamBuilder<List<ScanResult>>(
        stream: FlutterBluePlus.scanResults,
        builder: (context, snap) {
          final found = (snap.data ?? [])
              .where((r) => heart(r) || r.advertisementData.advName.isNotEmpty)
              .toList()
            ..sort((a, b) => (heart(b) ? 1 : 0) - (heart(a) ? 1 : 0));
          return ListView(children: [
            for (final r in found)
              ListTile(
                leading: Icon(heart(r) ? Icons.favorite : Icons.bluetooth),
                title: Text(r.advertisementData.advName.isEmpty ? 'Датчик' : r.advertisementData.advName),
                subtitle: Text(r.device.remoteId.str),
                onTap: () {
                  final name = r.advertisementData.advName;
                  store.add(r.device.remoteId.str, name.isEmpty ? 'Датчик ${store.sensors.length + 1}' : name);
                  Navigator.pop(context);
                },
              ),
          ]);
        },
      ),
    );
  }
}

class Monitor extends StatelessWidget {
  const Monitor({super.key});

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(
        backgroundColor: Colors.black,
        title: StreamBuilder(
          stream: Stream.periodic(const Duration(seconds: 1)),
          builder: (_, __) {
            final t = DateTime.now();
            final on = store.sensors.where((s) => s.link == Link.on).length;
            return Text('$on / ${store.sensors.length}   ${date(t)} ${clock(t)}', style: const TextStyle(fontSize: 15));
          },
        ),
      ),
      body: ListenableBuilder(
        listenable: store,
        builder: (_, __) => ListView(children: [
          for (final s in store.sensors)
            Container(
              height: 150,
              margin: const EdgeInsets.all(4),
              decoration: BoxDecoration(border: Border.all(color: Color(s.color))),
              child: Row(children: [
                SizedBox(
                  width: 110,
                  child: Column(mainAxisAlignment: MainAxisAlignment.center, children: [
                    Text(s.name, maxLines: 1, style: TextStyle(color: Color(s.color))),
                    Text(s.link == Link.on && s.hr > 0 ? '${s.hr}' : '---',
                        style: const TextStyle(fontSize: 46, color: Colors.greenAccent)),
                    Text(s.battery == null ? linkText[s.link]! : 'Заряд: ${s.battery}%',
                        style: const TextStyle(fontSize: 11)),
                  ]),
                ),
                Expanded(child: CustomPaint(size: Size.infinite, painter: Graph(s))),
              ]),
            ),
        ]),
      ),
    );
  }
}

class Graph extends CustomPainter {
  Graph(this.s);
  final Sensor s;

  @override
  void paint(Canvas canvas, Size size) {
    final grid = Paint()..color = const Color(0xFF002200);
    for (var i = 1; i < 10; i++) {
      canvas.drawLine(Offset(size.width * i / 10, 0), Offset(size.width * i / 10, size.height), grid);
    }
    for (var i = 1; i < 5; i++) {
      canvas.drawLine(Offset(0, size.height * i / 5), Offset(size.width, size.height * i / 5), grid);
    }
    if (s.link != Link.on || s.history.length < 2) return;
    final low = s.history.reduce((a, b) => a < b ? a : b) - 10;
    final high = s.history.reduce((a, b) => a > b ? a : b) + 10;
    final path = Path();
    for (var i = 0; i < s.history.length; i++) {
      final x = size.width * (120 - s.history.length + i) / 119;
      final y = size.height * (0.9 - 0.8 * (s.history[i] - low) / (high - low));
      i == 0 ? path.moveTo(x, y) : path.lineTo(x, y);
    }
    canvas.drawPath(
        path,
        Paint()
          ..color = Color(s.color)
          ..style = PaintingStyle.stroke
          ..strokeWidth = 2);
  }

  @override
  bool shouldRepaint(Graph old) => true;
}
