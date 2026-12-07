import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:anzan/display.dart';
import 'package:anzan/history.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:audioplayers/audioplayers.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:provider/provider.dart';
import 'package:intl/intl.dart';
import 'package:flutter_cache_manager/flutter_cache_manager.dart';
import 'package:mp3_info/mp3_info.dart';
import 'package:wakelock_plus/wakelock_plus.dart';

import 'config.dart';
import 'locale_web.dart' if (dart.library.io) 'locale_platform.dart';
import 'posthog.dart';
import 'settings.dart';

bool _hasWarningBeenShown = false;
bool _hasPlayerBeenInitialized = false;
final prefs = SharedPreferencesAsync();

int compareVersion(String v1, String v2) {
  var v1s = v1.split('.');
  var v2s = v2.split('.');
  int sign = 1;
  if (v2s.length > v1s.length) {
    List<String> tmp = v2s.toList();
    v2s = v1s.toList();
    v1s = tmp;
    sign = -1;
  }
  int n, m;
  for (var i = 0; i < v1s.length; i++) {
    n = int.parse(v1s[i]);
    if (i > v2s.length - 1) {
      m = 0;
    } else {
      m = int.parse(v2s[i]);
    }
    if (n > m) {
      return -1 * sign;
    } else if (n < m) {
      return sign;
    }
  }
  return 0;
}

void main() async {
  if (kIsWeb) {
    if (windowLocationHostname() == '127.0.0.1') {
      AppConfig.host = windowLocationOrigin();
    }
  }
  if (kReleaseMode) {
    debugPrint = (String? message, {int? wrapWidth}) {};
  } else {
    AppConfig.host = 'http://127.0.0.1:5000';
    if (Platform.isAndroid) {
      AppConfig.host = 'http://10.0.2.2:5000';
    }
  }
  AppConfig.locale = detectedSystemLocale;

  WidgetsFlutterBinding.ensureInitialized();

  await getSettings(prefs);

  String source = 'Unknown';
  if (kIsWeb) {
    source = 'Web';
  } else if (Platform.isWindows) {
    source = 'Windows';
  } else if (Platform.isAndroid) {
    source = 'Android';
  } else if (Platform.isLinux) {
    source = 'Linux';
  } else if (Platform.isMacOS) {
    source = 'macOS';
  } else if (Platform.isIOS) {
    source = 'iOS';
  }
  AppConfig.platform = source;
  if (const bool.fromEnvironment('dart.tool.dart2wasm')) {
    AppConfig.platform = '${AppConfig.platform}/Wasm';
  }
  AppConfig.userAgent = AppConfig.userAgent.replaceAll(
    'platform',
    AppConfig.platform,
  );

  // check pref first
  if (AppConfig.distinctId.isEmpty && AppConfig.isAnalyticsAllowed) {
    AppConfig.distinctId = getDistinctId();
    await prefs.setString('distinctId', AppConfig.distinctId);
  }

  if (kReleaseMode && AppConfig.isAnalyticsAllowed) {
    posthog(AppConfig.distinctId, 'app_started', {
      'source': source,
      'version': AppConfig.appVersion,
    });
  } else {
    debugPrint(
      "posthog('${AppConfig.distinctId}', 'app_started', {'source': $source, 'version': ${AppConfig.appVersion}});",
    );
  }

  runApp(
    MultiProvider(
      providers: [
        ChangeNotifierProvider(create: (context) => NumberModel()),
        ChangeNotifierProvider(create: (context) => ThemeModeModel()),
      ],
      child: MyApp(prefs),
    ),
  );
}

class MyApp extends StatelessWidget {
  const MyApp(SharedPreferencesAsync prefs, {super.key});

  @override
  Widget build(BuildContext context) {
    return Consumer<ThemeModeModel>(
      builder: (context, tMM, child) {
        return MaterialApp(
          title: 'Mental Calculation',
          theme: ThemeData(
            colorScheme: const ColorScheme.light(
              primary: green,
              secondary: lightBrown,
            ),
          ),
          darkTheme: ThemeData(
            colorScheme: const ColorScheme.dark(
              primary: lightGreen,
              secondary: lightBrown,
            ),
          ),
          themeMode: tMM.themeMode,
          home: Shortcuts(
            shortcuts: <ShortcutActivator, Intent>{
              SingleActivator(LogicalKeyboardKey.keyR, alt: true):
                  const RetryIntent(),
            },
            child: const MyHomePage(title: 'Anzan'),
          ),
        );
      },
    );
  }
}

class MyHomePage extends StatefulWidget {
  const MyHomePage({super.key, required this.title});

  final String title;

  @override
  State<MyHomePage> createState() => _MyHomePageState();
}

class _MyHomePageState extends State<MyHomePage> {
  int _indx = 0;
  bool isReplayable = false;
  bool isPlaying = false;
  bool showAnswer = false;
  List<int> numbers = [];
  List<Uint8List> sounds = [];
  late TextStyle style;
  late AudioPlayer? player;
  TextEditingController textEditingController = TextEditingController();
  late FocusNode answerFocusNode, playFocusNode;
  Timer? t1, t2, t3, t4, t5;
  bool isPlayButtonDisabled = false;
  RichText answerText = RichText(text: const TextSpan(text: ''));
  final _headers = {
    'X-Custom-Ua': AppConfig.userAgent,
    'X-Distinct-ID': AppConfig.distinctId,
  };
  String _cookieHeader = '';
  final Map<String, Uint8List> myCache = {};
  bool isDownloadingSounds = false;

  @override
  void initState() {
    super.initState();

    answerFocusNode = FocusNode();
    playFocusNode = FocusNode();
    try {
      player = AudioPlayer();
      _hasPlayerBeenInitialized = true;
    } catch (e) {
      player = null;
      AppConfig.useTTS = false;
    }

    WidgetsBinding.instance.addPostFrameCallback((_) async {
      Provider.of<ThemeModeModel>(
        context,
        listen: false,
      ).setThemeMode(AppConfig.themeMode);

      try {
        final req = await httpClient.get(
          Uri.parse('${AppConfig.host}/tools/tts?lang_list=1&version=1'),
          headers: _headers,
        );
        if (req.statusCode == 200) {
          // collect all cookies
          final cookies = [
            for (var value
                in req.headersSplitValues['set-cookie'] ?? <String>[])
              Cookie.fromSetCookieValue(value),
          ];
          // turn them into a string for later header
          _cookieHeader = cookies.map((c) => '${c.name}=${c.value}').join('; ');
          final resp = json.decode(req.body);
          for (var l in resp['languages']) {
            AppConfig.languages.add(l);
          }
          //debugPrint(AppConfig.languages.toString());
          final version = resp['version'];
          if (AppConfig.updateNotificationCount < 3 &&
              compareVersion(AppConfig.appVersion, version) == 1) {
            // show a dialog about the new version
            if (context.mounted) {
              const redOnDark = Color.fromARGB(255, 0xF3, 0x74, 0x74);
              const redOnLight = Color.fromARGB(255, 0xBD, 0x37, 0x37);
              Color red = redOnDark;
              if (Theme.of(context).scaffoldBackgroundColor.computeLuminance() <
                  0.179) {
                red = redOnLight;
              }
              if (!kIsWeb) {
                AppConfig.updateNotificationCount += 1;
                await prefs.setInt(
                  'updateNotificationCount',
                  AppConfig.updateNotificationCount,
                );
                ScaffoldMessenger.of(context).showSnackBar(
                  SnackBar(
                    duration: const Duration(seconds: 30),
                    content: Center(
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          const Text('A new release is available'),
                          const SizedBox(width: 15),
                          Icon(Icons.new_releases, color: red),
                        ],
                      ),
                    ),
                    showCloseIcon: true,
                    action: SnackBarAction(
                      label: 'Go to website',
                      textColor: red,
                      onPressed: () {
                        launchUrl(
                          Uri.parse('https://www.sorobanexam.org/anzan.html'),
                        );
                      },
                    ),
                  ),
                );
              }
            }
          }
        }
      } catch (e) {
        AppConfig.useTTS = false;
        debugPrint(e.toString());
      }

      if (!_hasWarningBeenShown &&
          (AppConfig.languages.isEmpty || !_hasPlayerBeenInitialized)) {
        _hasWarningBeenShown = true;
        String title, content;
        if (!_hasPlayerBeenInitialized) {
          title = 'Error initliazing audio library';
          content =
              'TTS will be disabled. On linux, this might be because you are missing the gstreamer package and/or its plugins';
        } else {
          title = 'Error fetching the TTS languages list';
          content =
              'There was a network error while retrieving the TTS language list. TTS will be disabled.\n'
              'Please relaunch or reload the app to retry once your internet connection is up and running.';
        }
        showDialog(
          context: context,
          builder: (context) {
            return AlertDialog(
              title: Text(title),
              content: Text(
                content,
                style: Theme.of(context).textTheme.bodyMedium,
              ),
              actions: <Widget>[
                TextButton(
                  style: TextButton.styleFrom(
                    textStyle: Theme.of(context).textTheme.labelLarge,
                  ),
                  child: const Text('OK'),
                  onPressed: () {
                    Navigator.of(context).pop();
                  },
                ),
              ],
            );
          },
        );
      }
    });
  }

  @override
  void dispose() async {
    textEditingController.dispose();
    answerFocusNode.dispose();
    playFocusNode.dispose();
    if (player != null) {
      await player!.dispose();
      player = null;
    }
    super.dispose();
  }

  // dart Random.nextInt() can't handle int bigger than 2^32
  int _generateRandomBigInteger(int startInt, int maxInt, Random rnd) {
    final minLength = startInt.toString().length;
    final maxLength = maxInt.toString().length;

    if (minLength < 1 || maxLength < minLength) {
      throw ArgumentError('Invalid length parameters ($minLength, $maxLength)');
    }

    final randomLength = rnd.nextInt(maxLength - minLength + 1) + minLength;

    StringBuffer randomNumber;
    int rn;
    do {
      randomNumber = StringBuffer();
      randomNumber.write(rnd.nextInt(9) + 1);
      for (int i = 1; i < randomLength; i++) {
        randomNumber.write(rnd.nextInt(10));
      }
      rn = int.parse(randomNumber.toString());
    } while (rn < startInt || rn > maxInt);
    return rn;
  }

  int _generateRandomInteger(int startInt, int maxInt, Random rnd) {
    final minLength = startInt.toString().length;
    // if more than 9 digits or > 2^32, don't use dart Random()
    if (minLength > 9) {
      return _generateRandomBigInteger(startInt, maxInt, rnd);
    } else {
      return rnd.nextInt(maxInt - startInt + 1) + startInt;
    }
  }

  void _generateNumbers(int length, int digits, bool allowNegative) {
    Random rnd;
    try {
      rnd = Random.secure();
      debugPrint('Using Random.secure()');
    } on UnsupportedError {
      debugPrint('Random.secure() is not supported');
      rnd = Random();
    }
    int startInt = pow(10, digits - 1).toInt();
    int maxInt = pow(10, digits).toInt() - 1;
    //debugPrint('startInt=$startInt, maxInt=$maxInt');
    numbers = [];
    int sum = 0, nextNum;
    for (int i = 0; i < length; i++) {
      nextNum = _generateRandomInteger(startInt, maxInt, rnd);
      if (allowNegative && sum > startInt) {
        bool isNegative = rnd.nextInt(2) == 1 ? true : false;
        if (isNegative) {
          nextNum =
              -1 * _generateRandomInteger(startInt, min(sum, maxInt), rnd);
        }
      }
      sum += nextNum;
      numbers.add(nextNum);
    }
    debugPrint(numbers.toString());
  }

  RichText currentOperation(List<int> op, bool showSum) {
    final ThemeData theme = Theme.of(context);
    final TextStyle textStyle = theme.textTheme.bodyLarge!;

    List<TextSpan> textSpans = [];
    int n;
    for (var i = 1; i < op.length; i++) {
      n = op[i];
      textSpans.add(
        TextSpan(
          text: n > 0 ? ' + ' : ' - ',
          style: textStyle.copyWith(
            fontWeight: FontWeight.bold,
            color: n > 0 ? Colors.grey[500] : Colors.grey[700],
          ),
        ),
      );
      textSpans.add(
        TextSpan(
          text: NumberFormat.decimalPattern(AppConfig.locale).format(n.abs()),
          style: textStyle,
        ),
      );
    }
    if (showSum) {
      textSpans.add(TextSpan(text: ' = ', style: textStyle));
      final sum = op.fold<int>(0, (p, c) => p + c);
      textSpans.add(
        TextSpan(
          text: NumberFormat.decimalPattern(AppConfig.locale).format(sum),
          style: textStyle.copyWith(fontWeight: FontWeight.bold),
        ),
      );
    }
    final answerText = RichText(
      text: TextSpan(
        text: NumberFormat.decimalPattern(AppConfig.locale).format(op[0]),
        style: textStyle,
        children: textSpans,
      ),
    );
    return answerText;
  }

  Future<void> _nextRandomNumber(BuildContext context) async {
    if (!isPlaying) return;

    final numberModel = Provider.of<NumberModel>(context, listen: false);
    //debugPrint(_indx.toString());
    if (_indx == numbers.length) {
      WakelockPlus.disable();

      if (player != null) {
        await player!.stop();
      }
      setState(() {
        if (!AppConfig.useContinuousMode) {
          isPlaying = false;
        }
        isReplayable = true;
      });

      AppConfig.history.add((op: numbers, success: null));
      if (AppConfig.history.length > AppConfig.maxHistoryLength) {
        AppConfig.history.removeRange(
          0,
          AppConfig.history.length - AppConfig.maxHistoryLength,
        );
      }

      t3 = Timer(Duration(milliseconds: AppConfig.timeout), () {
        numberModel.setNumber('?');
        numberModel.setVisible(true);
        if (!showAnswer && !AppConfig.useContinuousMode) {
          textEditingController.clear();
          answerFocusNode.requestFocus();
        }
        setState(() {
          answerText = currentOperation(numbers.sublist(0, _indx), true);
        });

        t4 = Timer(Duration(milliseconds: 2 * AppConfig.timeout), () {
          if (AppConfig.useContinuousMode) {
            setState(() {
              answerText = currentOperation(numbers.sublist(0, _indx), true);
              isPlaying = true;
            });
            t5 = Timer(Duration(milliseconds: AppConfig.pause), () {
              // ignore: use_build_context_synchronously
              if (context.mounted) {
                _startPlay(context);
              }
            });
          }
        });
      });

      return;
    }
    final n = NumberFormat.decimalPattern(
      AppConfig.locale,
    ).format(numbers[_indx]);
    String nm = n;
    if (AppConfig.useNegNumber && _indx > 0 && numbers[_indx] > 0) {
      nm = '+$n';
    }
    numberModel.setNumber(nm);
    numberModel.setVisible(true);
    int timeFlash = AppConfig.timeFlash;
    if (AppConfig.useTTS && _hasPlayerBeenInitialized && sounds.isNotEmpty) {
      final media = BytesSource(sounds[_indx], mimeType: 'audio/mpeg');
      if (player != null) {
        await player!.setSource(media);
        final duration = MP3Processor.fromBytes(
          sounds[_indx],
        ).duration.inMilliseconds;
        if (duration > timeFlash) {
          timeFlash = duration;
        }
        await player!.resume();
      }
    }
    t1 = Timer(Duration(milliseconds: timeFlash), () async {
      numberModel.setVisible(false);
      _indx++;
      t2 = Timer(Duration(milliseconds: AppConfig.timeout), () async {
        await _nextRandomNumber(context);
      });
    });
  }

  void _replay() {
    _indx = 0;
    if (isPlaying) {
      WakelockPlus.enable();
      _nextRandomNumber(context);
    }
  }

  void _launchReplay() {
    setState(() {
      isPlaying = true;
    });
    Provider.of<NumberModel>(context, listen: false).setVisible(false);
    t3?.cancel();
    t4?.cancel();
    t5?.cancel();
    _replay();
  }

  Future<void> _getSounds(BuildContext context) async {
    var futures = <Future>[];
    var keys = <String>[];

    setState(() => isDownloadingSounds = true);

    for (var i = 0; i < numbers.length; i++) {
      String n = numbers[i].abs().toString();
      if (AppConfig.useNegNumber) {
        if (i > 0) {
          if (numbers[i] > 0) {
            n = '\u002b $n';
          } else {
            n = '\u2212 $n';
          }
        }
      }
      n = Uri.encodeQueryComponent(n);
      final key = 'lang=${AppConfig.ttsLocale}&number=$n';
      keys.add(key);
      final uri = '${AppConfig.host}/tools/tts?$key';
      final headers = _headers;
      if (_cookieHeader.isNotEmpty && !kIsWeb) {
        headers['cookie'] = _cookieHeader;
      }

      Future future;
      if (kIsWeb) {
        // use the regular http client
        if (myCache.containsKey(key)) {
          future = Future.value(myCache[key]);
        } else {
          future = httpClient
              .get(Uri.parse(uri), headers: headers)
              .timeout(const Duration(seconds: 20));
        }
      } else {
        /* DefaultCacheManager() does not work on web:
          - does not use the browser's cache and does not cache
          - does not send the headers, hence the correct cookie
          */
        future = DefaultCacheManager()
            .getSingleFile(uri, headers: headers)
            .timeout(const Duration(seconds: 20));
      }
      futures.add(future);
    }
    try {
      var results = await Future.wait(futures, eagerError: true);
      int count = 0;
      for (var r in results) {
        if (kIsWeb) {
          try {
            if (r.statusCode != 200) {
              throw Exception("Status code is not 200");
            }
            sounds.add(r.bodyBytes);
            myCache[keys[count]] = r.bodyBytes;
          } on NoSuchMethodError {
            sounds.add(r);
          }
        } else {
          sounds.add(r.readAsBytesSync());
        }
        count++;
      }
      setState(() => isDownloadingSounds = false);
    } catch (e) {
      setState(() => isDownloadingSounds = false);
      sounds.clear();

      debugPrint(e.toString());
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          duration: Duration(
            milliseconds:
                numbers.length * (AppConfig.timeFlash + AppConfig.timeout),
          ),
          content: const Center(
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text('Error fetching some sound(s)'),
                SizedBox(width: 15),
                Icon(Icons.error, color: Colors.red),
              ],
            ),
          ),
          showCloseIcon: true,
        ),
      );
    }
  }

  void _startPlay(BuildContext context) async {
    _indx = 0;
    textEditingController.clear();
    //playFocusNode.unfocus();
    _generateNumbers(
      AppConfig.numRowInt,
      AppConfig.numDigit,
      AppConfig.useNegNumber,
    );
    sounds.clear();
    if (_hasPlayerBeenInitialized &&
        AppConfig.languages.isNotEmpty &&
        AppConfig.languages.contains(AppConfig.ttsLocale) &&
        AppConfig.useTTS) {
      await _getSounds(context);
    }
    setState(() {
      isReplayable = false;
    });
    if (context.mounted) {
      answerFocusNode.unfocus();
      Provider.of<NumberModel>(context, listen: false).setNumber('');
    }

    WakelockPlus.enable();

    Future.delayed(Duration(milliseconds: AppConfig.timeout), () async {
      await _nextRandomNumber(context);
    });
  }

  void _checkAnswer(BuildContext context) {
    final sum = numbers.fold<int>(0, (p, c) => p + c);
    String msg;
    Icon icon = const Icon(null);

    ScaffoldMessenger.of(context).removeCurrentSnackBar();

    try {
      final sol = int.parse(textEditingController.text);
      if (sol == sum) {
        msg = 'The answer is correct';
        icon = const Icon(Icons.check_circle_rounded, color: Colors.green);
        AppConfig.history[AppConfig.history.length - 1] = (
          op: AppConfig.history[AppConfig.history.length - 1].op,
          success: true,
        );
      } else {
        msg = 'The answer is incorrect';
        icon = const Icon(Icons.cancel_rounded, color: Colors.red);
        AppConfig.history[AppConfig.history.length - 1] = (
          op: AppConfig.history[AppConfig.history.length - 1].op,
          success: false,
        );
      }
      playFocusNode.requestFocus();
    } catch (e) {
      msg = 'The answer is not a number';
      icon = const Icon(Icons.error, color: Colors.red);
    }

    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Center(
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [Text(msg), const SizedBox(width: 15), icon],
          ),
        ),
        showCloseIcon: true,
      ),
    );
  }

  void _togglePlayPause(BuildContext context) async {
    setState(() {
      isPlaying = !isPlaying;
    });
    if (!isPlaying) {
      WakelockPlus.disable();

      isPlayButtonDisabled = true;
      Future.delayed(const Duration(seconds: 1), () {
        setState(() {
          isPlayButtonDisabled = false;
        });
      });
      Provider.of<NumberModel>(context, listen: false).setVisible(false);
      await player?.stop();
      t1?.cancel();
      t2?.cancel();
      t3?.cancel();
      t4?.cancel();
      t5?.cancel();
    } else {
      Provider.of<NumberModel>(context, listen: false).setVisible(false);
      answerText = RichText(text: const TextSpan(text: ''));
      _startPlay(context);
    }
  }

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final TextStyle textStyle = theme.textTheme.bodyLarge!;
    final List<Widget> aboutBoxChildren = <Widget>[
      const SizedBox(height: 24),
      SizedBox(
        width: 550,
        child: RichText(
          text: TextSpan(
            children: <TextSpan>[
              TextSpan(
                text: 'Flash Anzan',
                style: textStyle.copyWith(fontWeight: FontWeight.bold),
              ),
              TextSpan(text: ' is a ', style: textStyle),
              TextSpan(
                text: 'flutter',
                style: textStyle.copyWith(fontStyle: FontStyle.italic),
              ),
              TextSpan(
                text: ' based GUI made to help you practice ',
                style: textStyle,
              ),
              TextSpan(
                text: 'anzan',
                style: textStyle.copyWith(fontStyle: FontStyle.italic),
              ),
              TextSpan(
                text: ', i.e. mental calculation while visualising a ',
                style: textStyle,
              ),
              TextSpan(
                text: 'soroban',
                style: textStyle.copyWith(fontStyle: FontStyle.italic),
              ),
              TextSpan(text: ' or an ', style: textStyle),
              TextSpan(
                text: 'abacus',
                style: textStyle.copyWith(fontStyle: FontStyle.italic),
              ),
              TextSpan(
                text:
                    '. You can also just practice mental calculation, or practice with a real soroban, if you like.\n\n'
                    'Check our website at ',
                style: textStyle,
              ),
              TextSpan(
                style: textStyle.copyWith(color: theme.colorScheme.primary),
                text: 'https://www.sorobanexam.org',
                recognizer: TapGestureRecognizer()
                  ..onTap = () async {
                    await launchUrl(Uri.parse('https://www.sorobanexam.org'));
                  },
              ),
              TextSpan(style: textStyle, text: ' for more information and '),
              TextSpan(
                text: 'exercices exam',
                style: textStyle.copyWith(
                  fontStyle: FontStyle.italic,
                  fontWeight: FontWeight.bold,
                ),
              ),
              TextSpan(
                text: ' to help you improve on using the soroban.',
                style: textStyle,
              ),
            ],
          ),
        ),
      ),
      const SizedBox(height: 24),
      SizedBox(
        width: 550,
        child: RichText(
          textAlign: TextAlign.justify,
          text: TextSpan(
            text: GPL3,
            style: textStyle.copyWith(
              fontFamily: 'mono',
              fontSize: 12,
              fontWeight: FontWeight.w600,
            ),
          ),
        ),
      ),
    ];

    return Actions(
      actions: <Type, Action<Intent>>{RetryIntent: RetryAction(_launchReplay)},
      child: LayoutBuilder(
        builder: (context, constraints) {
          double aboutImageSize = 128;
          if (constraints.maxWidth < 300) {
            aboutImageSize = 0;
          } else if (constraints.maxWidth < 400) {
            aboutImageSize = 48;
          } else if (constraints.maxWidth < 450) {
            aboutImageSize = 64;
          } else if (constraints.maxWidth < 500) {
            aboutImageSize = 96;
          }

          return Scaffold(
            appBar: AppBar(
              backgroundColor: lightBrown,
              foregroundColor: Colors.black,
              title: Text(widget.title),
              actions: [
                IconButton(
                  onPressed: () {
                    debugPrint('answerText=${answerText.text.toPlainText()}');
                    if (answerText.text.toPlainText().isEmpty) {
                      answerText = RichText(
                        text: TextSpan(
                          text: 'Operation will be visible here',
                          style: TextStyle(
                            color: Theme.of(context).colorScheme.onSurface,
                            fontStyle: FontStyle.italic,
                          ),
                        ),
                      );
                    }
                    setState(() {
                      showAnswer = !showAnswer;
                    });
                  },
                  icon: Icon(
                    showAnswer ? Icons.visibility : Icons.visibility_off,
                  ),
                ),
                IconButton(
                  onPressed: () {
                    Navigator.of(context).push(
                      MaterialPageRoute(
                        builder: (context) => const HistoryRoute(),
                      ),
                    );
                  },
                  icon: const Icon(Icons.history),
                ),
                IconButton(
                  onPressed: () async {
                    await Navigator.of(context).push(
                      MaterialPageRoute(
                        builder: (context) => const SettingsRoute(),
                      ),
                    );
                    await saveSettings(prefs);
                  },
                  icon: const Icon(Icons.settings),
                ),
              ],
            ),
            drawer: Drawer(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  DrawerHeader(
                    decoration: const BoxDecoration(color: lightBrown),
                    child: Column(
                      mainAxisAlignment: MainAxisAlignment.start,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            Expanded(
                              child: Image.asset(
                                'assets/soroban-rounded-256x256.webp',
                                fit: BoxFit.contain,
                                height: 96,
                                width: 96,
                              ),
                            ),
                            const SizedBox(width: 15),
                            Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  'Flash Anzan',
                                  style: TextStyle(
                                    color: Colors.black,
                                    fontSize: Theme.of(
                                      context,
                                    ).textTheme.headlineMedium!.fontSize,
                                  ),
                                ),
                                Text(
                                  AppConfig.appVersion,
                                  style: TextStyle(
                                    color: Colors.black,
                                    fontSize: Theme.of(
                                      context,
                                    ).textTheme.labelLarge!.fontSize,
                                  ),
                                ),
                              ],
                            ),
                          ],
                        ),
                        const SizedBox(height: 15),
                        Expanded(
                          flex: 1,
                          child: InkWell(
                            onTap: () async {
                              await launchUrl(
                                Uri.parse('https://www.sorobanexam.org'),
                              );
                            },
                            child: const Text(
                              'sorobanexam.org',
                              style: TextStyle(
                                color: Colors.black,
                                fontWeight: FontWeight.bold,
                              ),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                  Expanded(
                    flex: 1,
                    child: ListView(
                      children: [
                        ListTile(
                          leading: const Icon(Icons.history),
                          title: const Text('History'),
                          onTap: () async {
                            Navigator.pop(context); // close the drawer, first
                            await Navigator.of(context).push(
                              MaterialPageRoute(
                                builder: (context) => const HistoryRoute(),
                              ),
                            );
                          },
                        ),
                        ListTile(
                          leading: const Icon(Icons.settings),
                          title: const Text('Settings'),
                          onTap: () async {
                            Navigator.pop(context); // close the drawer, first
                            await Navigator.of(context).push(
                              MaterialPageRoute(
                                builder: (context) => const SettingsRoute(),
                              ),
                            );
                            await saveSettings(prefs);
                          },
                        ),
                        AboutListTile(
                          icon: const Icon(Icons.info),
                          applicationIcon: Image.asset(
                            'assets/soroban-rounded-256x256.webp',
                            width: aboutImageSize,
                            height: aboutImageSize,
                          ),
                          applicationName: 'Flash Anzan',
                          applicationVersion:
                              '${AppConfig.appVersion} (${AppConfig.commit}) [${AppConfig.platform}]',
                          applicationLegalese:
                              "Copyright © 2025-2026\nsolsTiCe d'Hiver <solstice.dhiver@sorobanexam.org>\nGPL-3.0-or-later",
                          aboutBoxChildren: aboutBoxChildren,
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
            body: Stack(
              alignment: AlignmentDirectional.center,
              children: [
                // using Visibility() seems to conflict with the Visibility() inside myDisplay()
                if (AppConfig.useTTS &&
                    AppConfig.languages.isNotEmpty &&
                    _hasPlayerBeenInitialized)
                  Positioned(
                    top: 0.0,
                    left: 0.0,
                    child: SizedBox(
                      height: 3.0,
                      width: MediaQuery.sizeOf(context).width,
                      child: isDownloadingSounds
                          ? LinearProgressIndicator(
                              backgroundColor: Theme.of(
                                context,
                              ).secondaryHeaderColor,
                            )
                          : Container(
                              color: Theme.of(context).secondaryHeaderColor,
                            ),
                    ),
                  ),
                Positioned(
                  top: 0.0,
                  bottom: 32.0,
                  left: 0.0,
                  child: Container(
                    width: MediaQuery.sizeOf(context).width,
                    margin: const EdgeInsets.all(16.0),
                    child: Visibility(visible: showAnswer, child: answerText),
                  ),
                ),
                const Positioned.fill(child: MyDisplay()),
              ],
            ),
            bottomNavigationBar: BottomAppBar(
              color: lightBrown,
              child: Row(
                spacing: 10.0,
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  IconButton(
                    iconSize: 32.0,
                    icon: Icon(
                      Icons.replay,
                      color:
                          (isReplayable &&
                              ((!showAnswer &&
                                      !isPlaying &&
                                      !AppConfig.useContinuousMode) ||
                                  AppConfig.useContinuousMode))
                          ? Colors.white
                          : Colors.black,
                    ),
                    style: IconButton.styleFrom(
                      backgroundColor: green,
                      disabledBackgroundColor: lightBrown,
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(10.0),
                      ),
                    ),
                    onPressed:
                        isReplayable &&
                            ((!showAnswer &&
                                    !isPlaying &&
                                    !AppConfig.useContinuousMode) ||
                                AppConfig.useContinuousMode)
                        ? _launchReplay
                        : null,
                  ),
                  SizedBox(
                    width: 150,
                    child: TextField(
                      focusNode: answerFocusNode,
                      cursorColor: Colors.black,
                      style: Theme.of(
                        context,
                      ).textTheme.bodyLarge!.copyWith(color: Colors.black),
                      keyboardType: TextInputType.number,
                      maxLines: 1,
                      controller: textEditingController,
                      enabled:
                          !showAnswer &&
                          !isPlaying &&
                          _indx == AppConfig.numRowInt,
                      onSubmitted: (value) => _checkAnswer(context),
                      decoration: const InputDecoration(
                        isDense: true,
                        border: OutlineInputBorder(
                          borderSide: BorderSide(color: Colors.black),
                        ),
                        enabledBorder: OutlineInputBorder(
                          borderSide: BorderSide(color: Colors.black),
                        ),
                        focusedBorder: OutlineInputBorder(
                          borderSide: BorderSide(color: Colors.black),
                        ),
                        labelText: 'Your answer',
                        labelStyle: TextStyle(color: Colors.black),
                        hintStyle: TextStyle(color: Colors.black),
                      ),
                    ),
                  ),
                  IconButton(
                    iconSize: 32.0,
                    icon: Icon(
                      Icons.input,
                      color:
                          !(showAnswer ||
                              isPlaying ||
                              _indx != AppConfig.numRowInt)
                          ? Colors.white
                          : Colors.black,
                    ),
                    style: IconButton.styleFrom(
                      backgroundColor: green,
                      disabledBackgroundColor: lightBrown,
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(10.0),
                      ),
                    ),
                    onPressed:
                        (showAnswer ||
                            isPlaying ||
                            _indx != AppConfig.numRowInt)
                        ? null
                        : () {
                            if (isPlaying) return;
                            _checkAnswer(context);
                          },
                  ),
                ],
              ),
            ),
            floatingActionButtonLocation:
                FloatingActionButtonLocation.centerFloat,
            floatingActionButton: FloatingActionButton(
              focusNode: playFocusNode,
              backgroundColor: green,
              foregroundColor: Colors.white,
              onPressed: isPlayButtonDisabled
                  ? null
                  : () => _togglePlayPause(context),
              child: Icon(isPlaying ? Icons.stop : Icons.play_arrow),
            ),
          );
        },
      ),
    );
  }
}

class RetryIntent extends Intent {
  const RetryIntent();
}

class RetryAction extends Action<RetryIntent> {
  RetryAction(this.callback);

  Function callback;
  // we use a callback because we need to access private field of the main widget
  // that does not work with a CallbackAction?!...

  @override
  Object? invoke(covariant RetryIntent intent) {
    callback();

    return null;
  }
}
