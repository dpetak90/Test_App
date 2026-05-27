import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_blue_plus/flutter_blue_plus.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:file_picker/file_picker.dart';

void main() async {
  WidgetsFlutterBinding.ensureInitialized();
  SystemChrome.setPreferredOrientations([
    DeviceOrientation.portraitUp,
    DeviceOrientation.portraitDown,
  ]);
  runApp(const FridayClimbingApp());
}

class FridayClimbingApp extends StatelessWidget {
  const FridayClimbingApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Friday\'s Climbing',
      theme: ThemeData(
        primarySwatch: Colors.blue,
        brightness: Brightness.dark,
        scaffoldBackgroundColor: const Color(0xFFE8E0D0),
        appBarTheme: const AppBarTheme(
          backgroundColor: Color(0xFFE8E0D0),
          elevation: 0,
          centerTitle: true,
          foregroundColor: Colors.black87,
        ),
      ),
      home: const FridayClimbingHomePage(),
    );
  }
}

class SavedRoute {
  final String name;
  final List<Hold> holds;
  final DateTime date;
  final int rows;
  final int cols;

  SavedRoute({
    required this.name,
    required this.holds,
    required this.date,
    required this.rows,
    required this.cols,
  });

  Map<String, dynamic> toJson() {
    return {
      'name': name,
      'holds':
          holds.map((h) => {'index': h.index, 'type': h.type.index}).toList(),
      'date': date.toIso8601String(),
      'rows': rows,
      'cols': cols,
    };
  }

  factory SavedRoute.fromJson(Map<String, dynamic> json) {
    return SavedRoute(
      name: json['name'],
      holds: (json['holds'] as List)
          .map((h) => Hold(
                index: h['index'],
                type: HoldType.values[h['type']],
              ))
          .toList(),
      date: DateTime.parse(json['date']),
      rows: json['rows'] ?? 18,
      cols: json['cols'] ?? 11,
    );
  }
}

class FridayClimbingHomePage extends StatefulWidget {
  const FridayClimbingHomePage({super.key});

  @override
  State<FridayClimbingHomePage> createState() => _FridayClimbingHomePageState();
}

class _FridayClimbingHomePageState extends State<FridayClimbingHomePage> {
  // ==================== KONFIGURACIJA PLOČE ====================
  int rows = 18;
  int cols = 11;
  int totalLeds = 198;
  int maxHoldsPerRoute = 15;
  String boardName = "GemistBoard";

  // BLE varijable
  BluetoothDevice? device;
  BluetoothCharacteristic? rxCharacteristic;
  bool connected = false;
  bool lightsOn = false;
  List<ScanResult> scanResults = [];
  bool isScanning = false;

  final Guid serviceUuid = Guid("6e400001-b5a3-f393-e0a9-e50e24dcca9e");
  final Guid rxUuid = Guid("6e400002-b5a3-f393-e0a9-e50e24dcca9e");
  final Guid txUuid = Guid("6e400003-b5a3-f393-e0a9-e50e24dcca9e");

  List<Hold?> holds = [];

  // Spremljene rute
  List<SavedRoute> savedRoutes = [];
  List<SavedRoute> filteredRoutes = [];

  // Pretraga
  String searchQuery = "";

  // UI stanje
  bool showEditor = false;
  int currentRouteIndex = -1;
  bool isEditMode = true;

  // Zoom stanje
  double _zoomScale = 1.0;
  Offset _zoomOffset = Offset.zero;

  // OTA stanje
  bool isUpdating = false;
  int otaProgress = 0;
  String otaStatus = "";

  @override
  void initState() {
    super.initState();
    _loadSettings();
    initBle();
    loadSavedRoutes();
  }

  Future<void> _loadSettings() async {
    final prefs = await SharedPreferences.getInstance();
    setState(() {
      rows = prefs.getInt('matrix_rows') ?? 18;
      cols = prefs.getInt('matrix_cols') ?? 11;
      maxHoldsPerRoute = prefs.getInt('max_holds') ?? 15;
      boardName = prefs.getString('board_name') ?? "GemistBoard";
      totalLeds = rows * cols;
      holds = List.filled(totalLeds, null);
    });
  }

  Future<void> _saveSettings() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt('matrix_rows', rows);
    await prefs.setInt('matrix_cols', cols);
    await prefs.setInt('max_holds', maxHoldsPerRoute);
    await prefs.setString('board_name', boardName);
  }

  // ==================== JSON KONFIGURACIJA ZA ESP32 ====================

  Future<void> _sendConfigToESP32() async {
    if (rxCharacteristic == null) {
      _showSnackBar("Not connected to ESP32!", Colors.red);
      return;
    }

    Map<String, dynamic> config = {
      "boardName": boardName,
      "matrix": {
        "rows": rows,
        "cols": cols,
        "maxHoldsPerRoute": maxHoldsPerRoute
      },
      "ble": {
        "serviceUuid": serviceUuid.toString(),
        "rxUuid": rxUuid.toString(),
        "txUuid": txUuid.toString()
      }
    };

    String jsonString = json.encode(config);
    String command = "CFG:$jsonString";

    try {
      await rxCharacteristic!
          .write(utf8.encode(command), withoutResponse: false);
      _showSnackBar(
          "Configuration sent to ESP32! Board will restart...", Colors.green);

      // Čekamo da se ESP32 restartira pa zatvorimo vezu
      await Future.delayed(Duration(seconds: 2));
      await disconnectDevice();
      _showSnackBar(
          "Board is restarting with new name. Please reconnect.", Colors.blue);
    } catch (e) {
      _showSnackBar("Failed to send config: $e", Colors.red);
    }
  }

  // ==================== OTA UPDATE FUNKCIJE ====================

  Future<void> _otaUpdateFromFile() async {
    if (rxCharacteristic == null) {
      _showSnackBar("Not connected to ESP32!", Colors.red);
      return;
    }

    PermissionStatus status = await Permission.storage.request();
    if (!status.isGranted) {
      _showSnackBar("Storage permission required for OTA!", Colors.red);
      return;
    }

    try {
      FilePickerResult? result = await FilePicker.platform.pickFiles(
        type: FileType.custom,
        allowedExtensions: ['bin'],
      );

      if (result == null) return;

      setState(() {
        isUpdating = true;
        otaProgress = 0;
        otaStatus = "Preparing...";
      });

      File file = File(result.files.single.path!);
      List<int> firmwareBytes = await file.readAsBytes();

      print("📁 File size: ${firmwareBytes.length} bytes");

      if (firmwareBytes.length < 10000) {
        _showSnackBar("File too small! Not a valid firmware.", Colors.red);
        setState(() {
          isUpdating = false;
        });
        return;
      }

      // Povećaj chunk size na max BLE paketa (509 - header)
      int chunkSize = 490; // Povećano s 480 na 490
      int totalChunks = (firmwareBytes.length / chunkSize).ceil();

      _showSnackBar("Sending ${(firmwareBytes.length / 1024).toInt()} KB...",
          Colors.blue);

      // Smanji delay na minimum
      int delayMs = 5; // Smanjeno s 15 na 5ms

      for (int i = 0; i < totalChunks; i++) {
        int start = i * chunkSize;
        int end = (start + chunkSize) < firmwareBytes.length
            ? start + chunkSize
            : firmwareBytes.length;
        List<int> chunk = firmwareBytes.sublist(start, end);

        String header = "OTA:$i:$totalChunks:";
        List<int> headerBytes = utf8.encode(header);
        List<int> data = [];
        data.addAll(headerBytes);
        data.addAll(chunk);

        await rxCharacteristic!.write(data, withoutResponse: false);

        // Minimalni delay samo svakih 10 chunkova umjesto svakog
        if (i % 10 == 0 && delayMs > 0) {
          await Future.delayed(Duration(milliseconds: delayMs));
        }

        if (mounted && i % 100 == 0) {
          setState(() {
            otaProgress = ((i + 1) / totalChunks * 100).toInt();
            otaStatus = "${otaProgress}%";
          });
        }
      }

      print("📤 Sending OTA:DONE");
      List<int> doneBytes = utf8.encode("OTA:DONE");
      await rxCharacteristic!.write(doneBytes, withoutResponse: false);

      _showSnackBar("Firmware sent! ESP32 will restart...", Colors.green);
      await Future.delayed(Duration(seconds: 2));
    } catch (e) {
      print("❌ OTA Error: $e");
      _showSnackBar("OTA Update failed: $e", Colors.red);
    } finally {
      if (mounted) {
        setState(() {
          isUpdating = false;
        });
      }
    }
  }

  void _showOTADialog() {
    showDialog(
      context: context,
      builder: (context) {
        return AlertDialog(
          title: const Text('ESP32 Firmware Update'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Text('Select a firmware file (.bin) to upload via BLE'),
              const SizedBox(height: 16),
              const Icon(Icons.system_update, size: 48, color: Colors.orange),
              const SizedBox(height: 16),
              const Text(
                '⚠️ Warning: Do not disconnect during update!',
                style: TextStyle(color: Colors.red, fontSize: 12),
              ),
              const Text(
                'ESP32 will restart automatically after update.',
                style: TextStyle(fontSize: 12),
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('Cancel'),
            ),
            ElevatedButton.icon(
              icon: const Icon(Icons.attach_file),
              label: const Text('Choose firmware file'),
              onPressed: () {
                Navigator.pop(context);
                _otaUpdateFromFile();
              },
            ),
          ],
        );
      },
    );
  }

  // ==================== POSTAVKE ====================

  void _showSettingsDialog() {
    int tempRows = rows;
    int tempCols = cols;
    int tempMaxHolds = maxHoldsPerRoute;
    String tempBoardName = boardName;

    showDialog(
      context: context,
      builder: (context) {
        return StatefulBuilder(
          builder: (context, setStateDialog) {
            return AlertDialog(
              title: const Text('Settings'),
              content: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    // Board Name
                    const Text('Board Name',
                        style: TextStyle(fontWeight: FontWeight.bold)),
                    const SizedBox(height: 8),
                    TextField(
                      controller: TextEditingController(text: tempBoardName),
                      decoration: const InputDecoration(
                        hintText: 'Board name',
                        border: OutlineInputBorder(),
                        filled: true,
                        fillColor: Colors.white,
                      ),
                      onChanged: (value) {
                        tempBoardName = value;
                      },
                    ),
                    const SizedBox(height: 16),
                    const Divider(),

                    // Matrix Size
                    const Text('Matrix Size',
                        style: TextStyle(fontWeight: FontWeight.bold)),
                    Row(
                      children: [
                        const Text('Rows: ', style: TextStyle(fontSize: 16)),
                        Expanded(
                          child: Slider(
                            value: tempRows.toDouble(),
                            min: 1,
                            max: 30,
                            divisions: 29,
                            label: tempRows.toString(),
                            onChanged: (value) {
                              setStateDialog(() {
                                tempRows = value.toInt();
                              });
                            },
                          ),
                        ),
                        SizedBox(
                          width: 50,
                          child: Text(
                            tempRows.toString(),
                            style: const TextStyle(fontSize: 16),
                            textAlign: TextAlign.center,
                          ),
                        ),
                      ],
                    ),
                    Row(
                      children: [
                        const Text('Cols: ', style: TextStyle(fontSize: 16)),
                        Expanded(
                          child: Slider(
                            value: tempCols.toDouble(),
                            min: 1,
                            max: 30,
                            divisions: 29,
                            label: tempCols.toString(),
                            onChanged: (value) {
                              setStateDialog(() {
                                tempCols = value.toInt();
                              });
                            },
                          ),
                        ),
                        SizedBox(
                          width: 50,
                          child: Text(
                            tempCols.toString(),
                            style: const TextStyle(fontSize: 16),
                            textAlign: TextAlign.center,
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 16),
                    const Divider(),

                    // Route Settings
                    const Text('Route Settings',
                        style: TextStyle(fontWeight: FontWeight.bold)),
                    Row(
                      children: [
                        const Text('Max holds: ',
                            style: TextStyle(fontSize: 16)),
                        Expanded(
                          child: Slider(
                            value: tempMaxHolds.toDouble(),
                            min: 1,
                            max: 30,
                            divisions: 29,
                            label: tempMaxHolds.toString(),
                            onChanged: (value) {
                              setStateDialog(() {
                                tempMaxHolds = value.toInt();
                              });
                            },
                          ),
                        ),
                        SizedBox(
                          width: 50,
                          child: Text(
                            tempMaxHolds.toString(),
                            style: const TextStyle(fontSize: 16),
                            textAlign: TextAlign.center,
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 16),
                    const Divider(),

                    // Total LEDs
                    const Text('Total LEDs',
                        style: TextStyle(fontWeight: FontWeight.bold)),
                    Container(
                      padding: const EdgeInsets.all(8),
                      color: Colors.grey.shade200,
                      child: Text(
                        '${tempRows * tempCols} LEDs',
                        style: const TextStyle(fontWeight: FontWeight.bold),
                      ),
                    ),
                    const SizedBox(height: 16),
                    const Divider(),

                    // ESP32 Communication
                    const Text('ESP32 Communication',
                        style: TextStyle(fontWeight: FontWeight.bold)),
                    const SizedBox(height: 8),
                    ElevatedButton.icon(
                      icon: const Icon(Icons.sync, size: 18),
                      label:
                          const Text('Send config to ESP32 (restarts board)'),
                      onPressed: () {
                        setState(() {
                          rows = tempRows;
                          cols = tempCols;
                          maxHoldsPerRoute = tempMaxHolds;
                          boardName = tempBoardName;
                        });
                        Navigator.pop(context);
                        _sendConfigToESP32();
                      },
                      style: ElevatedButton.styleFrom(
                        backgroundColor: Colors.blue,
                        foregroundColor: Colors.white,
                      ),
                    ),
                    const SizedBox(height: 8),
                    ElevatedButton.icon(
                      icon: const Icon(Icons.system_update, size: 18),
                      label: const Text('OTA Update Firmware'),
                      onPressed: () {
                        Navigator.pop(context);
                        _showOTADialog();
                      },
                      style: ElevatedButton.styleFrom(
                        backgroundColor: Colors.orange,
                        foregroundColor: Colors.white,
                      ),
                    ),
                  ],
                ),
              ),
              actions: [
                TextButton(
                  onPressed: () => Navigator.pop(context),
                  child: const Text('Cancel'),
                ),
                ElevatedButton(
                  onPressed: () async {
                    setState(() {
                      rows = tempRows;
                      cols = tempCols;
                      maxHoldsPerRoute = tempMaxHolds;
                      boardName = tempBoardName;
                    });
                    await _saveSettings();
                    Navigator.pop(context);
                    _showSnackBar(
                        'Settings saved: ${rows}x${cols}, max ${maxHoldsPerRoute} holds',
                        Colors.green);
                    if (showEditor) {
                      closeEditor();
                    }
                  },
                  child: const Text('Apply'),
                ),
              ],
            );
          },
        );
      },
    );
  }

  void _resetZoom() {
    setState(() {
      _zoomScale = 1.0;
      _zoomOffset = Offset.zero;
    });
  }

  // ==================== SPREMANJE RUTA ====================

  Future<void> loadSavedRoutes() async {
    final prefs = await SharedPreferences.getInstance();
    final String? routesJson = prefs.getString('saved_routes');
    if (routesJson != null) {
      final List<dynamic> decoded = json.decode(routesJson);
      setState(() {
        savedRoutes = decoded.map((r) => SavedRoute.fromJson(r)).toList();
        savedRoutes.sort((a, b) => b.date.compareTo(a.date));
        _filterRoutes();
      });
    }
  }

  void _filterRoutes() {
    if (searchQuery.isEmpty) {
      filteredRoutes = List.from(savedRoutes);
    } else {
      filteredRoutes = savedRoutes
          .where((route) =>
              route.name.toLowerCase().contains(searchQuery.toLowerCase()))
          .toList();
    }
    setState(() {});
  }

  int getCurrentHoldCount() {
    return holds.whereType<Hold>().length;
  }

  Future<void> saveCurrentRoute(String name) async {
    final activeHolds = holds.whereType<Hold>().toList();
    if (activeHolds.isEmpty) {
      _showSnackBar("No holds to save!", Colors.orange);
      return;
    }

    final newRoute = SavedRoute(
      name: name,
      holds: activeHolds,
      date: DateTime.now(),
      rows: rows,
      cols: cols,
    );

    savedRoutes.insert(0, newRoute);
    _filterRoutes();

    final prefs = await SharedPreferences.getInstance();
    final String routesJson =
        json.encode(savedRoutes.map((r) => r.toJson()).toList());
    await prefs.setString('saved_routes', routesJson);

    _showSnackBar("Route '$name' saved!", Colors.green);

    closeEditor();
  }

  Future<void> deleteRoute(int index) async {
    final routeToDelete = filteredRoutes[index];
    final originalIndex = savedRoutes.indexWhere(
        (r) => r.name == routeToDelete.name && r.date == routeToDelete.date);

    setState(() {
      savedRoutes.removeAt(originalIndex);
      _filterRoutes();
      if (currentRouteIndex == originalIndex) {
        currentRouteIndex = -1;
      } else if (currentRouteIndex > originalIndex) {
        currentRouteIndex--;
      }
    });

    final prefs = await SharedPreferences.getInstance();
    final String routesJson =
        json.encode(savedRoutes.map((r) => r.toJson()).toList());
    await prefs.setString('saved_routes', routesJson);

    _showSnackBar("Route deleted", Colors.blue);
  }

  void openRoute(SavedRoute route) {
    if (route.rows != rows || route.cols != cols) {
      _showSnackBar(
        "This route was created for ${route.rows}x${route.cols} board.\n"
        "Current board is ${rows}x${cols}.",
        Colors.orange,
      );
      return;
    }

    final originalIndex = savedRoutes
        .indexWhere((r) => r.name == route.name && r.date == route.date);
    setState(() {
      holds = List.filled(totalLeds, null);
      for (var hold in route.holds) {
        if (hold.index < totalLeds) {
          holds[hold.index] = hold;
        }
      }
      currentRouteIndex = originalIndex;
      isEditMode = false;
      showEditor = true;
      lightsOn = true;
      _resetZoom();
    });
    _showSnackBar("Route: ${route.name}", Colors.blue);
    _sendCurrentRouteToBoard();
  }

  void newRoute() {
    setState(() {
      holds = List.filled(totalLeds, null);
      currentRouteIndex = -1;
      isEditMode = true;
      showEditor = true;
      lightsOn = false;
      _resetZoom();
    });
  }

  void closeEditor() {
    setState(() {
      showEditor = false;
      currentRouteIndex = -1;
      isEditMode = true;
      holds = List.filled(totalLeds, null);
      lightsOn = false;
      _resetZoom();
    });
  }

  void nextRoute() {
    if (filteredRoutes.isEmpty) return;

    int newIndex = currentRouteIndex + 1;
    if (newIndex >= savedRoutes.length) newIndex = 0;

    final route = savedRoutes[newIndex];
    if (route.rows != rows || route.cols != cols) {
      _showSnackBar("Route size mismatch", Colors.orange);
      return;
    }

    setState(() {
      holds = List.filled(totalLeds, null);
      for (var hold in route.holds) {
        if (hold.index < totalLeds) {
          holds[hold.index] = hold;
        }
      }
      currentRouteIndex = newIndex;
      isEditMode = false;
      lightsOn = true;
      _resetZoom();
    });
    _showSnackBar("Route: ${route.name}", Colors.blue);
    _sendCurrentRouteToBoard();
  }

  void previousRoute() {
    if (filteredRoutes.isEmpty) return;

    int newIndex = currentRouteIndex - 1;
    if (newIndex < 0) newIndex = savedRoutes.length - 1;

    final route = savedRoutes[newIndex];
    if (route.rows != rows || route.cols != cols) {
      _showSnackBar("Route size mismatch", Colors.orange);
      return;
    }

    setState(() {
      holds = List.filled(totalLeds, null);
      for (var hold in route.holds) {
        if (hold.index < totalLeds) {
          holds[hold.index] = hold;
        }
      }
      currentRouteIndex = newIndex;
      isEditMode = false;
      lightsOn = true;
      _resetZoom();
    });
    _showSnackBar("Route: ${route.name}", Colors.blue);
    _sendCurrentRouteToBoard();
  }

  void _sendCurrentRouteToBoard() {
    if (rxCharacteristic != null && lightsOn) {
      sendToBoard();
    } else if (rxCharacteristic != null && !lightsOn) {
      clearBoard();
    }
  }

  // ==================== MAPIRANJE ====================
  int getPhysicalIndex(int row, int col) {
    int columnOffset = col * rows;
    if (col % 2 == 0) {
      return columnOffset + (row - 1);
    } else {
      return columnOffset + (rows - row);
    }
  }

  // ==================== POMOĆNE FUNKCIJE ====================

  int countGreenCircles() {
    int count = 0;
    for (var hold in holds) {
      if (hold != null && hold.type == HoldType.start) {
        count++;
      }
    }
    return count;
  }

  int countRedCircles() {
    int count = 0;
    for (var hold in holds) {
      if (hold != null && hold.type == HoldType.end) {
        count++;
      }
    }
    return count;
  }

  bool isTopRowByPhysicalIndex(int physicalIndex) {
    for (int col = 0; col < cols; col++) {
      int index = getPhysicalIndex(rows, col);
      if (index == physicalIndex) return true;
    }
    return false;
  }

  HoldType getNextHoldType(
      HoldType? currentType, bool isTopRow, int greenCount, int redCount) {
    if (currentType == null) {
      if (isTopRow) {
        if (redCount < 2) {
          return HoldType.end;
        } else {
          return HoldType.regular;
        }
      } else {
        if (greenCount < 2) {
          return HoldType.start;
        } else {
          return HoldType.regular;
        }
      }
    }

    switch (currentType) {
      case HoldType.start:
        return HoldType.regular;
      case HoldType.regular:
        if (isTopRow) {
          return HoldType.none;
        } else if (redCount < 2) {
          return HoldType.end;
        } else {
          return HoldType.none;
        }
      case HoldType.end:
        if (isTopRow) {
          return HoldType.regular;
        } else {
          return HoldType.none;
        }
      default:
        return HoldType.regular;
    }
  }

  // ==================== BLE FUNKCIJE ====================

  Future<void> initBle() async {
    await [
      Permission.bluetoothScan,
      Permission.bluetoothConnect,
      Permission.location,
    ].request();
  }

  void startScan() {
    if (isScanning) return;
    setState(() {
      scanResults.clear();
      isScanning = true;
    });

    FlutterBluePlus.startScan(timeout: const Duration(seconds: 5));

    FlutterBluePlus.scanResults.listen((results) {
      setState(() {
        scanResults = results.where((result) {
          return result.advertisementData.serviceUuids.contains(serviceUuid);
        }).toList();
      });
    });

    Future.delayed(const Duration(seconds: 5), () async {
      await FlutterBluePlus.stopScan();
      setState(() {
        isScanning = false;
      });
    });
  }

  Future<void> connectToDevice(BluetoothDevice d) async {
    await FlutterBluePlus.stopScan();
    device = d;

    try {
      await device!.connect(timeout: const Duration(seconds: 10));
    } catch (e) {
      _showSnackBar("Connection failed: $e", Colors.red);
      return;
    }
    device!.connectionState.listen((state) {
      if (state == BluetoothConnectionState.disconnected) {
        setState(() {
          connected = false;
          device = null;
          rxCharacteristic = null;
          lightsOn = false;
        });
        _showSnackBar("Disconnected from board", Colors.orange);
      }
    });
    setState(() => connected = true);
    lightsOn = true;

    List<BluetoothService> services = await device!.discoverServices();
    for (var service in services) {
      if (service.uuid == serviceUuid) {
        for (var characteristic in service.characteristics) {
          if (characteristic.uuid == rxUuid) {
            rxCharacteristic = characteristic;
            _showSnackBar("Connected to ${device!.platformName}", Colors.green);
            try {
              await rxCharacteristic!
                  .write(utf8.encode("l##"), withoutResponse: false);
            } catch (e) {
              debugPrint("Failed to turn off LEDs: $e");
            }
            break;
          }
        }
      }
    }
  }

  Future<void> disconnectDevice() async {
    await device?.disconnect();
  }

  String encodeProblem() {
    List<Hold> activeHolds = holds.whereType<Hold>().toList();
    if (activeHolds.isEmpty) return "";
    String holdsString =
        activeHolds.map((h) => '${h.typeChar}${h.index}').join(',');
    return 'l#$holdsString#';
  }

  Future<void> sendToBoard() async {
    if (rxCharacteristic == null) {
      return;
    }
    String command = encodeProblem();
    if (command.isEmpty) {
      return;
    }
    try {
      await rxCharacteristic!
          .write(utf8.encode(command), withoutResponse: false);
      debugPrint("Route sent to board");
    } catch (e) {
      debugPrint("Failed to send to board: $e");
    }
  }

  Future<void> clearBoard() async {
    if (rxCharacteristic == null) {
      return;
    }
    try {
      await rxCharacteristic!.write(utf8.encode("l##"), withoutResponse: false);
      debugPrint("Board cleared");
    } catch (e) {
      debugPrint("Clear failed: $e");
    }
  }

  void _showSnackBar(String message, Color color) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(message),
        backgroundColor: color,
        duration: const Duration(seconds: 2),
        behavior: SnackBarBehavior.floating,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
      ),
    );
  }

  void toggleHold(int physicalIndex) {
    if (!isEditMode) {
      _showSnackBar("Tap ✏️ to edit this route", Colors.orange);
      return;
    }

    int currentCount = getCurrentHoldCount();
    Hold? existingHold = holds[physicalIndex];

    if (existingHold == null && currentCount >= maxHoldsPerRoute) {
      _showSnackBar(
          "Maximum $maxHoldsPerRoute holds per route!", Colors.orange);
      return;
    }

    setState(() {
      int greenCount = countGreenCircles();
      int redCount = countRedCircles();
      bool isTopRow = isTopRowByPhysicalIndex(physicalIndex);

      if (existingHold != null) {
        HoldType nextType =
            getNextHoldType(existingHold.type, isTopRow, greenCount, redCount);
        if (nextType == HoldType.none) {
          holds[physicalIndex] = null;
        } else {
          holds[physicalIndex] = Hold(index: physicalIndex, type: nextType);
        }
      } else {
        HoldType newType =
            getNextHoldType(null, isTopRow, greenCount, redCount);
        holds[physicalIndex] = Hold(index: physicalIndex, type: newType);
      }
    });
    if (lightsOn) {
      _sendCurrentRouteToBoard();
    }
  }

  void toggleLights() {
    setState(() {
      lightsOn = !lightsOn;
    });
    if (lightsOn) {
      _sendCurrentRouteToBoard();
      _showSnackBar("💡 Lights ON", Colors.green);
    } else {
      clearBoard();
      _showSnackBar("💡 Lights OFF", Colors.blue);
    }
  }

  Color getHoldBorderColor(Hold? hold) {
    if (hold == null) return Colors.transparent;
    switch (hold.type) {
      case HoldType.start:
        return const Color(0xFF4CAF50);
      case HoldType.end:
        return const Color(0xFFF44336);
      case HoldType.regular:
        return const Color(0xFF2196F3);
      default:
        return Colors.transparent;
    }
  }

  // ==================== DIALOG ZA SPREMANJE RUTE ====================

  void _showSaveRouteDialog() {
    final TextEditingController nameController = TextEditingController();

    showDialog(
      context: context,
      builder: (context) {
        return AlertDialog(
          title: const Text('Save Route'),
          content: TextField(
            controller: nameController,
            decoration: const InputDecoration(
              hintText: 'Route name',
              border: OutlineInputBorder(),
            ),
            autofocus: true,
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('Cancel'),
            ),
            ElevatedButton(
              onPressed: () {
                if (nameController.text.isNotEmpty) {
                  saveCurrentRoute(nameController.text);
                  Navigator.pop(context);
                }
              },
              child: const Text('Save'),
            ),
          ],
        );
      },
    );
  }

  // ==================== DIALOG ZA BLE UREĐAJE ====================

  void _showBLEDevicesDialog() {
    setState(() {
      scanResults.clear();
      isScanning = true;
    });

    FlutterBluePlus.startScan(timeout: const Duration(seconds: 5));

    StreamSubscription<List<ScanResult>>? subscription;
    subscription = FlutterBluePlus.scanResults.listen((results) {
      setState(() {
        scanResults = results.where((result) {
          return result.advertisementData.serviceUuids.contains(serviceUuid);
        }).toList();
      });
    });

    Future.delayed(const Duration(seconds: 5), () async {
      await FlutterBluePlus.stopScan();
      subscription?.cancel();
      setState(() {
        isScanning = false;
      });
    });

    showDialog(
      context: context,
      barrierDismissible: false,
      builder: (BuildContext context) {
        return StatefulBuilder(
          builder: (context, setStateDialog) {
            Future.delayed(Duration.zero, () {
              if (mounted) {
                setStateDialog(() {});
              }
            });

            return AlertDialog(
              title: const Row(
                children: [
                  Icon(Icons.bluetooth, color: Colors.blue),
                  SizedBox(width: 8),
                  Text('BLE Devices'),
                ],
              ),
              content: SizedBox(
                width: double.maxFinite,
                height: 300,
                child: scanResults.isEmpty && isScanning
                    ? const Center(
                        child: Column(
                          mainAxisAlignment: MainAxisAlignment.center,
                          children: [
                            CircularProgressIndicator(),
                            SizedBox(height: 16),
                            Text("Scanning for devices..."),
                          ],
                        ),
                      )
                    : scanResults.isEmpty && !isScanning
                        ? const Center(
                            child: Column(
                              mainAxisAlignment: MainAxisAlignment.center,
                              children: [
                                Icon(Icons.bluetooth_disabled,
                                    size: 48, color: Colors.grey),
                                SizedBox(height: 16),
                                Text("No compatible devices found."),
                              ],
                            ),
                          )
                        : ListView.builder(
                            itemCount: scanResults.length,
                            itemBuilder: (context, index) {
                              final r = scanResults[index];
                              final deviceName = r.device.platformName.isEmpty
                                  ? "Unknown Device"
                                  : r.device.platformName;
                              return ListTile(
                                leading: const Icon(Icons.bluetooth,
                                    color: Colors.blue),
                                title: Text(deviceName),
                                onTap: () {
                                  Navigator.pop(context);
                                  connectToDevice(r.device);
                                },
                              );
                            },
                          ),
              ),
              actions: [
                TextButton(
                  onPressed: () {
                    FlutterBluePlus.stopScan();
                    subscription?.cancel();
                    Navigator.pop(context);
                  },
                  child: const Text("Close"),
                ),
              ],
            );
          },
        );
      },
    );
  }

  // ==================== ZOOMABLE GRID ====================

  Widget _buildZoomableGrid() {
    return InteractiveViewer(
      minScale: 0.5,
      maxScale: 4.0,
      scaleEnabled: true,
      panEnabled: true,
      boundaryMargin: const EdgeInsets.all(20),
      child: _buildEditorView(),
    );
  }

  // ==================== BUILD ====================

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text(
          'Friday\'s Climbing',
          style: TextStyle(
            fontWeight: FontWeight.bold,
            letterSpacing: 1,
            color: Colors.black87,
          ),
        ),
        backgroundColor: const Color(0xFFE8E0D0),
        elevation: 0,
        leading: showEditor
            ? IconButton(
                icon: const Icon(Icons.arrow_back, color: Colors.black87),
                onPressed: closeEditor,
                tooltip: "Back",
              )
            : null,
        actions: [
          // Settings gumb
          IconButton(
            icon: const Icon(Icons.settings, color: Colors.black87),
            onPressed: _showSettingsDialog,
            tooltip: "Settings",
          ),
          // BLE ikona
          IconButton(
            icon: Icon(
              Icons.bluetooth,
              color: connected ? Colors.blue : Colors.grey,
            ),
            onPressed: () {
              if (connected) {
                disconnectDevice();
              } else {
                _showBLEDevicesDialog();
              }
            },
            tooltip: connected ? "Disconnect" : "Connect to board",
          ),
          // Bulb ikona
          if (showEditor)
            IconButton(
              icon: Icon(
                Icons.light_mode_rounded,
                color: lightsOn
                    ? const Color.fromARGB(255, 247, 195, 25)
                    : Colors.grey,
              ),
              onPressed: toggleLights,
              tooltip: lightsOn ? "Turn off lights" : "Turn on lights",
            ),
          if (showEditor && isEditMode) ...[
            IconButton(
              icon: const Icon(Icons.save, color: Colors.green),
              onPressed: _showSaveRouteDialog,
              tooltip: "Save route",
            ),
          ],
          if (showEditor && !isEditMode && currentRouteIndex != -1) ...[
            IconButton(
              icon: const Icon(Icons.edit, color: Colors.orange),
              onPressed: () {
                setState(() {
                  isEditMode = true;
                });
                _showSnackBar(
                    "Edit mode enabled - tap holds to modify", Colors.green);
              },
              tooltip: "Edit this route",
            ),
          ],
        ],
      ),
      body: Container(
        color: const Color(0xFFE8E0D0),
        child: showEditor ? _buildZoomableGrid() : _buildHomeScreen(),
      ),
    );
  }

  Widget _buildHomeScreen() {
    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.all(16),
          child: Row(
            children: [
              Expanded(
                child: TextField(
                  decoration: InputDecoration(
                    hintText: 'Search routes...',
                    prefixIcon: const Icon(Icons.search, color: Colors.black54),
                    border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(12),
                      borderSide: BorderSide.none,
                    ),
                    filled: true,
                    fillColor: const Color(0xFFD4CCC0),
                    contentPadding: const EdgeInsets.symmetric(vertical: 0),
                  ),
                  onChanged: (value) {
                    searchQuery = value;
                    _filterRoutes();
                  },
                ),
              ),
              const SizedBox(width: 12),
              FloatingActionButton.small(
                onPressed: newRoute,
                backgroundColor: Colors.blue,
                child: const Icon(Icons.add, color: Colors.white),
                tooltip: "New route (max $maxHoldsPerRoute holds)",
              ),
            ],
          ),
        ),
        Expanded(
          child: filteredRoutes.isEmpty
              ? Center(
                  child: Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      if (savedRoutes.isEmpty) ...[
                        const Text(
                          'Friday\'s Climbing',
                          style: TextStyle(
                            fontSize: 28,
                            fontWeight: FontWeight.bold,
                            color: Colors.black87,
                            letterSpacing: 2,
                          ),
                        ),
                        const SizedBox(height: 20),
                        Text(
                          'Matrix size: ${rows}x${cols}',
                          style: const TextStyle(
                            fontSize: 14,
                            color: Colors.black54,
                          ),
                        ),
                        Text(
                          'Max holds per route: $maxHoldsPerRoute',
                          style: const TextStyle(
                            fontSize: 12,
                            color: Colors.black54,
                          ),
                        ),
                        const SizedBox(height: 10),
                        const Text(
                          'Press + to create a new route',
                          style: TextStyle(
                            fontSize: 14,
                            color: Colors.black54,
                          ),
                        ),
                      ] else ...[
                        const Icon(Icons.search_off,
                            size: 64, color: Colors.black54),
                        const SizedBox(height: 16),
                        Text(
                          'No routes match "$searchQuery"',
                          style: const TextStyle(
                            fontSize: 14,
                            color: Colors.black54,
                          ),
                        ),
                      ],
                    ],
                  ),
                )
              : Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 16),
                      child: Row(
                        mainAxisAlignment: MainAxisAlignment.spaceBetween,
                        children: [
                          const Text(
                            'Saved Routes',
                            style: TextStyle(
                              fontSize: 18,
                              fontWeight: FontWeight.bold,
                              color: Colors.black87,
                            ),
                          ),
                          Text(
                            '${rows}x${cols}',
                            style: const TextStyle(
                              fontSize: 12,
                              color: Colors.black54,
                            ),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(height: 8),
                    Expanded(
                      child: ListView.builder(
                        itemCount: filteredRoutes.length,
                        itemBuilder: (context, index) {
                          final route = filteredRoutes[index];
                          return Dismissible(
                            key: Key(
                                '${route.name}_${route.date.toIso8601String()}'),
                            direction: DismissDirection.horizontal,
                            onDismissed: (direction) {
                              deleteRoute(index);
                            },
                            background: Container(
                              color: Colors.red,
                              alignment: Alignment.centerRight,
                              padding: const EdgeInsets.only(right: 20),
                              child:
                                  const Icon(Icons.delete, color: Colors.white),
                            ),
                            child: Card(
                              margin: const EdgeInsets.symmetric(
                                  horizontal: 16, vertical: 4),
                              color: const Color(0xFFD4CCC0),
                              shape: RoundedRectangleBorder(
                                borderRadius: BorderRadius.circular(12),
                              ),
                              child: ListTile(
                                leading:
                                    const Icon(Icons.route, color: Colors.blue),
                                title: Text(
                                  route.name,
                                  style: const TextStyle(
                                    color: Colors.black87,
                                    fontWeight: FontWeight.w500,
                                  ),
                                ),
                                subtitle: Text(
                                  '${route.date.day}.${route.date.month}.${route.date.year}  ${route.holds.length} holds',
                                  style: const TextStyle(color: Colors.black54),
                                ),
                                trailing: const Icon(Icons.chevron_right,
                                    color: Colors.black54),
                                onTap: () => openRoute(route),
                              ),
                            ),
                          );
                        },
                      ),
                    ),
                  ],
                ),
        ),
      ],
    );
  }

  Widget _buildEditorView() {
    final screenWidth = MediaQuery.of(context).size.width;
    final availableWidth = screenWidth - 45;
    double cellSize = availableWidth / cols;

    if (cellSize > 80) cellSize = 80;

    int currentHoldCount = getCurrentHoldCount();

    return Container(
      padding: const EdgeInsets.all(8),
      child: SingleChildScrollView(
        scrollDirection: Axis.vertical,
        child: SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              // OTA Progress indikator
              if (isUpdating)
                Container(
                  width: (cellSize * cols) + 45,
                  padding: const EdgeInsets.all(8),
                  color: Colors.orange.withOpacity(0.2),
                  child: Column(
                    children: [
                      const Text('Updating firmware...',
                          style: TextStyle(color: Colors.orange)),
                      const SizedBox(height: 4),
                      LinearProgressIndicator(value: otaProgress / 100),
                      const SizedBox(height: 4),
                      Text('$otaProgress%',
                          style: const TextStyle(
                              color: Colors.orange, fontSize: 12)),
                      if (otaStatus.isNotEmpty)
                        Text(otaStatus,
                            style: const TextStyle(
                                color: Colors.orange, fontSize: 10)),
                    ],
                  ),
                ),
              // Indikator rute
              if (savedRoutes.isNotEmpty && currentRouteIndex != -1)
                Container(
                  width: (cellSize * cols) + 45,
                  padding: const EdgeInsets.symmetric(vertical: 8),
                  color: isEditMode
                      ? Colors.green.withOpacity(0.1)
                      : Colors.blue.withOpacity(0.1),
                  child: Column(
                    children: [
                      Center(
                        child: Text(
                          isEditMode
                              ? '✏️ EDITING: ${savedRoutes[currentRouteIndex].name}'
                              : '👁️ VIEWING: ${savedRoutes[currentRouteIndex].name}',
                          style: TextStyle(
                            color: isEditMode ? Colors.green : Colors.blue,
                            fontWeight: FontWeight.bold,
                            fontSize: 14,
                          ),
                        ),
                      ),
                      if (isEditMode)
                        Center(
                          child: Text(
                            'Holds: $currentHoldCount / $maxHoldsPerRoute',
                            style: const TextStyle(
                              color: Colors.black54,
                              fontSize: 12,
                            ),
                          ),
                        ),
                      if (!isEditMode && savedRoutes.length > 1)
                        const Center(
                          child: Text(
                            '← swipe left/right to browse →',
                            style: TextStyle(
                              color: Colors.black54,
                              fontSize: 10,
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
              if (currentRouteIndex == -1 && isEditMode)
                Container(
                  width: (cellSize * cols) + 45,
                  padding: const EdgeInsets.symmetric(vertical: 8),
                  color: Colors.green.withOpacity(0.1),
                  child: Column(
                    children: [
                      const Center(
                        child: Text(
                          '✏️ NEW ROUTE',
                          style: TextStyle(
                            color: Colors.green,
                            fontWeight: FontWeight.bold,
                            fontSize: 14,
                          ),
                        ),
                      ),
                      Center(
                        child: Text(
                          'Holds: $currentHoldCount / $maxHoldsPerRoute',
                          style: const TextStyle(
                            color: Colors.black54,
                            fontSize: 12,
                          ),
                        ),
                      ),
                      Center(
                        child: Text(
                          'Matrix: ${rows}x${cols}',
                          style: const TextStyle(
                            color: Colors.black54,
                            fontSize: 10,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              // Red sa slovima (A-K)
              Row(
                children: [
                  const SizedBox(width: 45, height: 35),
                  ...List.generate(cols, (index) {
                    String letter = String.fromCharCode(65 + index);
                    return SizedBox(
                      width: cellSize,
                      height: 35,
                      child: Center(
                        child: Text(
                          letter,
                          style: const TextStyle(
                            color: Colors.black54,
                            fontWeight: FontWeight.bold,
                            fontSize: 12,
                          ),
                        ),
                      ),
                    );
                  }),
                ],
              ),
              // Redovi s brojevima i točkama
              ...List.generate(rows, (rowIndex) {
                int rowNumber = rows - rowIndex;
                int displayRow = rowNumber;

                return Row(
                  children: [
                    SizedBox(
                      width: 45,
                      height: cellSize,
                      child: Center(
                        child: Text(
                          rowNumber.toString(),
                          style: const TextStyle(
                            color: Colors.black54,
                            fontWeight: FontWeight.bold,
                            fontSize: 12,
                          ),
                        ),
                      ),
                    ),
                    ...List.generate(cols, (colIndex) {
                      int col = colIndex;
                      int physicalIndex = getPhysicalIndex(displayRow, col);
                      Hold? hold = (physicalIndex < holds.length)
                          ? holds[physicalIndex]
                          : null;

                      return GestureDetector(
                        onTap: () => toggleHold(physicalIndex),
                        child: Container(
                          width: cellSize,
                          height: cellSize,
                          color: Colors.transparent,
                          child: Center(
                            child: Stack(
                              alignment: Alignment.center,
                              children: [
                                Container(
                                  width: 6,
                                  height: 6,
                                  decoration: const BoxDecoration(
                                    color: Colors.black26,
                                    shape: BoxShape.circle,
                                  ),
                                ),
                                if (hold != null)
                                  Container(
                                    width: cellSize * 0.95,
                                    height: cellSize * 0.95,
                                    decoration: BoxDecoration(
                                      color: Colors.transparent,
                                      shape: BoxShape.circle,
                                      border: Border.all(
                                        color: getHoldBorderColor(hold),
                                        width: 4,
                                      ),
                                    ),
                                  ),
                              ],
                            ),
                          ),
                        ),
                      );
                    }),
                  ],
                );
              }),
            ],
          ),
        ),
      ),
    );
  }
}

// ==================== MODELI ====================

enum HoldType { start, end, regular, l, f, m, none }

class Hold {
  final int index;
  final HoldType type;

  Hold({required this.index, required this.type});

  String get typeChar {
    switch (type) {
      case HoldType.start:
        return 'S';
      case HoldType.end:
        return 'E';
      case HoldType.regular:
        return 'R';
      case HoldType.l:
        return 'L';
      case HoldType.f:
        return 'F';
      case HoldType.m:
        return 'M';
      case HoldType.none:
        return '';
    }
  }
}
