import 'package:flutter/material.dart';
import 'package:google_maps_flutter/google_maps_flutter.dart';

void main() {
  runApp(Map01());
  
}

class Map01 extends StatelessWidget {
  const Map01({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      debugShowCheckedModeBanner: false,
      home: AppMap(),
    );
  }
}



class AppMap extends StatefulWidget {
  const AppMap({super.key});

  @override
  State<AppMap> createState() => _AppMapState();
}

class _AppMapState extends State<AppMap> {
late GoogleMapController map;
LatLng locate = LatLng(16.246787691493985, 103.2521238848982); //Bkk

void CreateMap(GoogleMapController varMap){
  map = varMap;
}

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        leading: Icon(Icons.map),
        title: Text('Mapp',style: TextStyle(
          color: Colors.white
        ),),
        backgroundColor: Colors.deepOrangeAccent,
      ),
      body: GoogleMap(
        onMapCreated: CreateMap,
        initialCameraPosition: CameraPosition(
          target: locate,
          zoom: 10.0
        ) 
      
      ),
    );
  }
}
